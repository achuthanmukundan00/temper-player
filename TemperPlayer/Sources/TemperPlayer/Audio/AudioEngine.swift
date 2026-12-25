import AVFAudio
import CTemperPlayer
import Foundation
import os

/// Decodes files into a stream and keeps it playing on whatever output the Mac
/// is using.
///
/// All state belongs to `queue`. Files are opened and read on `reading`, so a slow
/// disk never delays a seek or a pitch change. Drawing uses `playhead`.
final class AudioEngine: @unchecked Sendable {
    enum Event {
        /// The item can be heard now, either started or reached without a gap.
        case began(PlaybackItem, duration: Double)
        /// The last item played to its end.
        case finished(PlaybackItem)
        case failed(PlaybackItem, Error)
        case time(PlaybackItem, Double)
        case output(name: String)
        /// The output could not be opened. It is being retried.
        case outputFailed(String)
    }

    /// Delivered on the main thread, in order.
    var onEvent: ((Event) -> Void)?

    private static let logger = Logger(subsystem: "com.temperplayer", category: "audio")
    fileprivate let queue = DispatchQueue(label: "com.temperplayer.engine", qos: .userInteractive)
    private let reading = DispatchQueue(label: "com.temperplayer.reading", qos: .userInitiated)
    private let chooseDevice: () -> OutputDevice?
    private let shared: OSAllocatedUnfairLock<Playhead>

    private var stream: AudioStream
    private var meters: AudioMeters
    private var output: OutputUnit?
    private var monitor: OutputMonitor?
    private var retry: DispatchWorkItem?
    private var retryDelay = 0.2

    private var wantsPlaying = false
    private var volume: Float = 1
    private var cents = 0.0

    /// Segments counted from the cue until the stream has put it in place.
    private var cued: [Segment]?
    private var origin: Int64 = 0
    private var segments: [Segment] = []
    /// Reader of the last segment, or nil once everything was read.
    private var reader: TrackReader?
    private var isReading = false
    /// Changes whenever reads in flight became pointless.
    private var generation = 0
    private var next: PlaybackItem?
    /// `next` was already appended, beginning at this many samples after the cue.
    private var joint: Int64?
    /// Why the last file ended early.
    private var damage: Error?
    private var inputEnded = false

    private var heard: PlaybackItem?
    private var finishReported = true
    private var timer: DispatchSourceTimer?
    private var ticks = 0
    private var lastCallbacks: UInt32 = 0
    private var stalledTicks = 0
    private var silentTicks = 0
    private var activity: NSObjectProtocol?

    private static let tick = 0.02
    private static let ahead = 0.35

    init(chooseDevice: @escaping () -> OutputDevice? = { OutputDevice.systemDefault }) {
        self.chooseDevice = chooseDevice
        let rate = Self.streamRate(for: chooseDevice())
        stream = AudioStream(sampleRate: rate)
        meters = AudioMeters(sampleRate: rate)
        shared = OSAllocatedUnfairLock(uncheckedState: Playhead(stream: stream, meters: meters))
        monitor = OutputMonitor(queue: queue) { [weak self] in self?.outputChanged() }
    }

    deinit {
        timer?.cancel()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
    }

    /// For drawing, from any thread.
    var playhead: Playhead { shared.withLockUnchecked { $0 } }

    // MARK: Commands

    func play(_ item: PlaybackItem, at time: Double = 0, paused: Bool = false) {
        queue.async { [self] in
            wantsPlaying = !paused
            next = nil
            open(item, at: time, program: nil)
            if wantsPlaying { startOutput() }
            publish()
        }
    }

    /// What follows the current item without a gap.
    func setNext(_ item: PlaybackItem?) {
        queue.async { [self] in
            guard item != next else { return }
            // Too late to exchange: the item is heard briefly, and whoever set
            // this sees `began` for something it no longer wants.
            if joint != nil || inputEnded {
                let end = joint ?? tp_stream_appended(stream.pointer)
                guard tp_stream_truncate(stream.pointer, end) else { return }
                generation += 1
                isReading = false
                reader = nil
                if joint != nil { dropLastSegment() }
                joint = nil
                inputEnded = false
                next = item
                continueWithNext()
            } else {
                next = item
            }
            publish()
        }
    }

    func pause() {
        queue.async { [self] in
            wantsPlaying = false
            tp_stream_set_playing(stream.pointer, false)
            publish()
        }
    }

    func resume() {
        queue.async { [self] in
            wantsPlaying = true
            startOutput()
            publish()
        }
    }

    func seek(to time: Double) {
        queue.async { [self] in
            guard let current = currentSegment else { return }
            // Anything appended after the current item is read again later.
            if joint != nil, let last = (cued ?? segments).last?.item { next = last == current.item ? nil : last }
            open(current.item, at: time, program: current.program >= 0 ? current.program : nil)
        }
    }

    func stop() {
        queue.async { [self] in
            wantsPlaying = false
            generation += 1
            isReading = false
            reader = nil
            next = nil
            joint = nil
            cued = nil
            heard = nil
            finishReported = true
            tp_stream_set_playing(stream.pointer, false)
            segments = []
            publish()
        }
    }

    /// Linear gain. Peaks above full scale are limited, not clipped.
    func setVolume(_ gain: Float) {
        queue.async { [self] in
            volume = gain
            tp_stream_set_volume(stream.pointer, gain)
        }
    }

    func setPitch(cents: Double) {
        queue.async { [self] in
            self.cents = cents
            tp_stream_set_cents(stream.pointer, cents)
            pump()
        }
    }

    /// Runs everything queued so far. For tests.
    func settle() { queue.sync {} }

    // MARK: Reading files

    private var currentSegment: Segment? {
        if let cued { return cued.first }
        let playhead = Playhead(stream: stream, meters: meters, latency: output?.latency ?? 0, segments: segments)
        return playhead.segment(at: playhead.position(at: HostClock.seconds))
    }

    /// Replaces everything not heard yet with `item` from `time` on.
    private func open(_ item: PlaybackItem, at time: Double, program: Int64?) {
        generation += 1
        let generation = generation
        reader = nil
        joint = nil
        isReading = true
        let rate = stream.sampleRate
        let preroll = Int64(tp_stream_preroll(stream.pointer))
        // Shown at once, before the file has been opened.
        cued = [Segment(item: item, start: 0, time: time, duration: .infinity, program: program ?? -1)]
        reading.async { [weak self] in
            let result = Result { () throws -> (TrackReader, Int64, Int64) in
                let reader = try TrackReader(path: item.path, sampleRate: rate)
                let start = max(0, min(Int64((time * rate).rounded()), reader.length))
                let first = max(0, start - preroll)
                reader.seek(to: first)
                return (reader, start, start - first)
            }
            self?.queue.async {
                guard let self, self.generation == generation else { return }
                self.isReading = false
                switch result {
                case .failure(let error):
                    self.fail(item, error)
                case .success(let (reader, start, lead)):
                    self.reader = reader
                    self.damage = nil
                    self.inputEnded = false
                    self.finishReported = false
                    self.cued = [Segment(item: item, start: 0, time: Double(start) / rate, duration: reader.duration, program: program ?? -1)]
                    tp_stream_cue(self.stream.pointer, Int32(lead))
                    self.startTimer()
                    self.read()
                }
            }
        }
    }

    private func read() {
        let count: Int32 = 8192
        guard !isReading, let reader, tp_stream_room(stream.pointer) >= count else { return }
        isReading = true
        let generation = generation
        reading.async { [weak self] in
            let result = Result { try reader.read(AVAudioFrameCount(count)) }
            self?.queue.async {
                guard let self, self.generation == generation else { return }
                self.isReading = false
                switch result {
                case .failure(let error):
                    // Play what was decoded, then report it.
                    Self.logger.error("Reading failed: \(error.localizedDescription)")
                    self.reader = nil
                    self.damage = error
                    self.inputEnded = true
                    tp_stream_end_input(self.stream.pointer)
                    self.pump()
                case .success(let buffer?):
                    if let (left, right) = buffer.stereo {
                        _ = tp_stream_append(self.stream.pointer, left, right, Int32(buffer.frameLength))
                    }
                    self.pump()
                    self.read()
                case .success(nil):
                    self.reader = nil
                    self.continueWithNext()
                }
            }
        }
    }

    /// The current file is read completely. Appends the next one directly.
    private func continueWithNext() {
        // With one item appended already, the one after it is not known until that
        // begins. If this one is short, the end moves again then.
        guard joint == nil, let item = next else {
            inputEnded = true
            tp_stream_end_input(stream.pointer)
            pump()
            return
        }
        let generation = generation
        let rate = stream.sampleRate
        isReading = true
        reading.async { [weak self] in
            let result = Result { try TrackReader(path: item.path, sampleRate: rate) }
            self?.queue.async {
                guard let self, self.generation == generation else { return }
                self.isReading = false
                guard case .success(let reader) = result else {
                    // Let the current track end. The failure is reported when
                    // the item is played by itself.
                    self.inputEnded = true
                    tp_stream_end_input(self.stream.pointer)
                    self.pump()
                    return
                }
                let start = tp_stream_appended(self.stream.pointer)
                self.joint = start
                self.reader = reader
                let segment = Segment(item: item, start: start, time: 0, duration: reader.duration, program: start)
                if self.cued != nil {
                    self.cued?.append(segment)
                } else {
                    var placed = segment
                    placed.start += self.origin
                    placed.program += self.origin
                    self.segments.append(placed)
                }
                self.publish()
                self.read()
            }
        }
    }

    private func dropLastSegment() {
        if cued != nil { cued?.removeLast() } else { segments.removeLast() }
    }

    private func fail(_ item: PlaybackItem, _ error: Error) {
        generation += 1
        reader = nil
        cued = nil
        next = nil
        joint = nil
        finishReported = true
        send(.failed(item, error))
    }

    // MARK: Running

    private func pump() {
        _ = tp_stream_pump(stream.pointer, Int32(Self.ahead * stream.sampleRate))
        guard let cued, cued.first?.duration != .infinity else { return }
        var origin: Int64 = 0
        guard tp_stream_origin(stream.pointer, &origin) else { return }
        // In place: from here on its samples are counted like all others.
        self.origin = origin
        let placed = cued.map { segment in
            var segment = segment
            segment.start += origin
            segment.program = segment.program < 0 ? segment.start : (segment.start == origin ? segment.program : segment.program + origin)
            return segment
        }
        segments = segments.filter { $0.start < origin }.suffix(6) + placed
        self.cued = nil
        publish()
    }

    private func startTimer() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: .now(), repeating: Self.tick, leeway: .milliseconds(3))
        timer.setEventHandler { [weak self] in self?.run() }
        self.timer = timer
        timer.resume()
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Playing music")
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    private func run() {
        ticks += 1
        pump()
        read()
        watch()

        let playhead = playhead
        let position = playhead.position(at: HostClock.seconds)
        if let segment = playhead.segment(at: position), cued == nil || cued?.first?.item == segment.item {
            if heard != segment.item {
                heard = segment.item
                // What comes after it is not decided yet.
                if joint != nil, segment == segments.last { joint = nil; next = nil }
                send(.began(segment.item, duration: segment.duration))
            }
            if ticks % 5 == 0 {
                if cued == nil { send(.time(segment.item, playhead.time(at: position, in: segment))) }
                // The display normally does this, but it may be hidden.
                meters.use { tp_meters_advance($0, stream.pointer, Int64(position), segment.program) }
            }
            if cued == nil, inputEnded, !finishReported, tp_stream_finished(stream.pointer),
               position >= Double(tp_stream_read_index(stream.pointer)) {
                finishReported = true
                wantsPlaying = false
                tp_stream_set_playing(stream.pointer, false)
                publish()
                send(damage.map { .failed(segment.item, $0) } ?? .finished(segment.item))
                damage = nil
            }
        }

        // After two quiet seconds the device is released.
        silentTicks = !wantsPlaying && cued == nil && tp_stream_idle(stream.pointer) ? silentTicks + 1 : 0
        if silentTicks > Int(2 / Self.tick) {
            silentTicks = 0
            output?.stop()
            stopTimer()
        }
    }

    private func publish() {
        let head = Playhead(stream: stream, meters: meters, latency: output?.latency ?? 0, segments: segments, isPlaying: wantsPlaying)
        shared.withLockUnchecked { $0 = head }
    }

    private func send(_ event: Event) {
        DispatchQueue.main.async { [weak self] in self?.onEvent?(event) }
    }

    // MARK: Output

    /// Rates the stream runs at. Faster devices get an even fraction, slower ones
    /// are converted by the output unit.
    static func streamRate(for device: OutputDevice?) -> Double {
        var rate = device?.sampleRate ?? 0
        while rate > 96000 { rate /= 2 }
        return rate >= 44100 ? rate : 48000
    }

    private func startOutput() {
        startTimer()
        if output == nil { openOutput() }
        guard let output else { return }
        do {
            try output.start()
            stalledTicks = 0
            retryDelay = 0.2
            tp_stream_set_playing(stream.pointer, wantsPlaying)
        } catch {
            retryOutput(error)
        }
    }

    private func openOutput() {
        guard let device = chooseDevice() else {
            retryOutput(OutputUnit.Failure(step: "Finding an output device", status: -1))
            return
        }
        monitor?.watch(device)
        do {
            // Keep the old stream, and with it the position, until the new device
            // proves to be usable.
            let rate = Self.streamRate(for: device)
            let target = rate == stream.sampleRate ? stream : AudioStream(sampleRate: rate)
            let unit = try OutputUnit(device: device, stream: target)
            if target !== stream { move(to: target) }
            output = unit
            tp_stream_set_volume(stream.pointer, volume)
            tp_stream_set_cents(stream.pointer, cents)
            publish()
            send(.output(name: device.name))
        } catch {
            retryOutput(error)
        }
    }

    /// Continues at the same time in the file with another sample rate.
    private func move(to target: AudioStream) {
        let old = playhead
        let position = old.position(at: HostClock.seconds)
        let current = cued?.first ?? old.segment(at: position)
        let time = cued?.first?.time ?? current.map { old.time(at: position, in: $0) }
        if joint != nil, let last = (cued ?? segments).last?.item, last != current?.item { next = last }
        let ended = cued == nil && finishReported
        stream = target
        meters = AudioMeters(sampleRate: target.sampleRate, continuing: old.meters)
        segments = []
        origin = 0
        inputEnded = false
        if let current, let time, !ended { open(current.item, at: time, program: nil) }
    }

    fileprivate func outputChanged() {
        guard let output else { return }
        // A device that vanished or was replaced differs in at least one of these.
        if let device = chooseDevice(), device == output.device, device.format == output.format { return }
        reopenOutput()
    }

    private func reopenOutput() {
        retry?.cancel()
        retry = nil
        output?.stop()
        output = nil
        stalledTicks = 0
        openOutput()
        if wantsPlaying, output != nil { startOutput() }
    }

    private func retryOutput(_ error: Error) {
        Self.logger.error("Output: \(String(describing: error), privacy: .public)")
        output?.stop()
        output = nil
        if retryDelay > 1 { send(.outputFailed(String(describing: error))) }
        guard wantsPlaying else { return }
        retry?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retry = nil
            if self.wantsPlaying { self.reopenOutput() }
        }
        retry = work
        queue.asyncAfter(deadline: .now() + retryDelay, execute: work)
        retryDelay = min(2, retryDelay * 2)
    }

    /// Some devices stop asking for audio without telling anyone.
    private func watch() {
        guard wantsPlaying, let output, output.isRunning else { return }
        let callbacks = tp_stream_callbacks(stream.pointer)
        stalledTicks = callbacks == lastCallbacks ? stalledTicks + 1 : 0
        lastCallbacks = callbacks
        if stalledTicks > Int(0.75 / Self.tick) {
            Self.logger.error("Output stalled. Reopening \(output.device.name, privacy: .public)")
            reopenOutput()
        }
    }
}

extension AudioEngine {
    /// Checks the output again, as after a notification from the system.
    func checkOutput() {
        queue.async { [self] in outputChanged() }
    }
}

extension AudioEngine {
    /// How far the limiter turned the sound down since the last call. 1 is not at all.
    func takeLowestGain() -> Float { tp_stream_take_lowest_gain(playhead.stream.pointer) }
}

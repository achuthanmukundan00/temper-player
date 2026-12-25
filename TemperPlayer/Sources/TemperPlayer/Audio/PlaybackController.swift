import Combine
import Foundation

/// Connects the queue to the audio engine.
@MainActor
final class PlaybackController: ObservableObject {
    @Published var playbackError: String?
    @Published private(set) var outputName = ""
    /// Lets the volume go up to 200%.
    @Published private(set) var allowsOverdrive: Bool

    static let maximumPitch: Float = 1200

    let engine: AudioEngine
    private let library: Database
    private let playerState: PlayerState
    private let settings: UserDefaults
    private var failedTrackIDs: Set<String> = []
    private var itemCount = 0
    private var current: PlaybackItem?
    /// Already handed to the engine to follow without a gap.
    private var upcoming: (item: PlaybackItem, trackID: String)?
    private var observers: Set<AnyCancellable> = []

    private enum Key {
        static let volume = "playback.volume"
        static let overdrive = "playback.overdrive"
        static let shuffle = "playback.shuffle"
        static let repeatMode = "playback.repeat"
    }

    init(engine: AudioEngine, library: Database, playerState: PlayerState, settings: UserDefaults = .standard) {
        self.engine = engine
        self.library = library
        self.playerState = playerState
        self.settings = settings
        allowsOverdrive = settings.bool(forKey: Key.overdrive)

        // Never start louder than 100%, whatever was set last time.
        playerState.volume = min(1, settings.object(forKey: Key.volume) as? Float ?? 1)
        playerState.repeatMode = PlayerState.RepeatMode(rawValue: settings.integer(forKey: Key.repeatMode)) ?? .off
        if settings.bool(forKey: Key.shuffle) != playerState.isShuffled { playerState.toggleShuffle() }
        engine.setVolume(Self.gain(playerState.volume))

        engine.onEvent = { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
        // Whatever changes the order can change what comes next.
        playerState.$queue.map { _ in () }
            .merge(with: playerState.$queueIndex.map { _ in () }, playerState.$repeatMode.map { _ in () })
            .debounce(for: .milliseconds(20), scheduler: DispatchQueue.main)
            .sink { [weak self] in MainActor.assumeIsolated { self?.updateUpcoming() } }
            .store(in: &observers)
    }

    /// 100% is the file's own level and 200% is 12 dB more.
    nonisolated static func gain(_ volume: Float) -> Float { volume * volume }

    // MARK: Commands

    func play(track: Track, context: [Track]? = nil, title: String = "Queue") {
        resetFailures()
        playerState.prepareToPlay(track: track, context: context ?? [track], title: title)
        start(track)
    }

    func playQueueItem(at index: Int) {
        guard let track = playerState.playQueueItem(at: index) else { return }
        resetFailures()
        start(track)
    }

    func togglePlayPause() {
        if playerState.isPlaying {
            pause()
        } else if playerState.currentTrack != nil {
            resume()
        } else if let queued = playerState.advanceToNext() {
            resetFailures()
            start(queued)
        } else if let track = playerState.selectedVisibleTrack ?? playerState.visibleTracks.first {
            play(track: track, context: playerState.visibleTracks, title: "Library")
        }
    }

    func pause() {
        engine.pause()
        playerState.isPlaying = false
    }

    func resume() {
        guard !playerState.isPlaying, let track = playerState.currentTrack else { return }
        resetFailures()
        let atEnd = playerState.duration > 0 && playerState.currentTime >= playerState.duration
        if current != nil, !atEnd {
            engine.resume()
            playerState.isPlaying = true
        } else {
            playerState.currentTime = 0
            start(track)
        }
    }

    func seek(to time: Double) {
        guard current != nil else { return }
        let clamped = max(0, min(time, playerState.duration))
        playerState.currentTime = clamped
        engine.seek(to: clamped)
    }

    func seek(by delta: Double) {
        seek(to: playerState.currentTime + delta)
    }

    func previous() {
        // Past the first seconds this restarts the current track.
        guard let track = playerState.retreatToPrevious() else { return }
        resetFailures()
        start(track)
    }

    func next() {
        guard let track = playerState.advanceToNext() else { return }
        resetFailures()
        start(track)
    }

    func enqueue(_ track: Track) { playerState.enqueue(track) }

    func enqueue(_ tracks: [Track]) { playerState.enqueue(tracks) }

    func enqueueNext(_ track: Track) { playerState.enqueueNext(track) }

    func removeQueueItem(at index: Int) {
        guard playerState.queue.indices.contains(index) else { return }
        if playerState.queueIndex == index {
            stop()
            resetFailures()
        }
        playerState.removeQueueItem(at: index)
    }

    @discardableResult
    func removeLibraryTracks(ids: Set<String>) -> Bool {
        guard library.deleteTracks(ids: ids) else { return false }
        if let track = playerState.currentTrack, ids.contains(track.id) {
            stop()
            resetFailures()
        }
        failedTrackIDs.subtract(ids)
        playerState.removeTracks(ids: ids)
        return true
    }

    func reconcileLibraryTracks() {
        playerState.reconcileLibraryTracks(library.tracks)
    }

    func clearUpcomingQueue() { playerState.clearUpcomingQueue() }

    func moveQueueItem(from source: Int, to destination: Int) {
        playerState.moveQueueItem(from: source, to: destination)
    }

    func setPitchShift(_ cents: Float) {
        let clamped = max(-Self.maximumPitch, min(Self.maximumPitch, cents.rounded()))
        playerState.pitchShift = clamped
        engine.setPitch(cents: Double(clamped))
    }

    var maximumVolume: Float { allowsOverdrive ? 2 : 1 }

    func setVolume(_ volume: Float) {
        let clamped = max(0, min(maximumVolume, volume))
        playerState.volume = clamped
        settings.set(clamped, forKey: Key.volume)
        engine.setVolume(Self.gain(clamped))
    }

    func setOverdrive(_ allowed: Bool) {
        allowsOverdrive = allowed
        settings.set(allowed, forKey: Key.overdrive)
        if playerState.volume > maximumVolume { setVolume(maximumVolume) }
    }

    func toggleShuffle() {
        playerState.toggleShuffle()
        settings.set(playerState.isShuffled, forKey: Key.shuffle)
    }

    func cycleRepeatMode() {
        playerState.cycleRepeatMode()
        settings.set(playerState.repeatMode.rawValue, forKey: Key.repeatMode)
    }

    // MARK: Engine

    private func handle(_ event: AudioEngine.Event) {
        switch event {
        case .began(let item, let duration): began(item, duration: duration)
        case .finished(let item) where item == current: finished()
        case .failed(let item, _) where item == current: failed()
        case .time(let item, let time) where item == current: playerState.currentTime = time
        case .output(let name): outputName = name
        case .outputFailed: playbackError = "The audio output is not responding. Retrying…"
        default: break
        }
        if case .output = event, playbackError?.hasPrefix("The audio output") == true { playbackError = nil }
    }

    private func began(_ item: PlaybackItem, duration: Double) {
        if item == current {
            failedTrackIDs.removeAll()
        } else if let upcoming, item == upcoming.item {
            // Reached without a gap. Let the queue catch up.
            self.upcoming = nil
            failedTrackIDs.removeAll()
            let track = playerState.repeatMode == .one ? playerState.currentTrack : playerState.advanceToNext()
            guard let track, track.id == upcoming.trackID else {
                if let track { start(track) } else { stop() }
                return
            }
            current = item
            playerState.currentTime = 0
        } else {
            // The queue changed too late to exchange what followed. Older items
            // are remains of what was playing before.
            guard let current, item.id > current.id else { return }
            finished()
            return
        }
        playerState.duration = duration
        if let track = playerState.currentTrack { library.recordPlayback(trackId: track.id) }
        updateUpcoming()
    }

    private func finished() {
        guard let track = playerState.currentTrack else { return }
        failedTrackIDs.removeAll()
        if playerState.repeatMode == .one {
            start(track)
        } else if let next = playerState.advanceToNext() {
            start(next)
        } else {
            playerState.finishCurrentTrack()
        }
    }

    private func failed() {
        guard let track = playerState.currentTrack else { return }
        reportFailure(track)
        // Not re-shuffled, or the search could miss files that do play.
        guard let next = playerState.advanceToNext(reshuffleOnRepeat: false) else { return giveUp() }
        start(next)
    }

    private func start(_ track: Track) {
        var candidate: Track? = track
        // At most one pass over the queue, skipping files that just failed.
        for _ in 0..<max(1, playerState.queue.count) {
            guard let track = candidate else { break }
            if !failedTrackIDs.contains(track.id) {
                let item = makeItem(track)
                current = item
                upcoming = nil
                playerState.isPlaying = true
                engine.play(item)
                return
            }
            candidate = playerState.advanceToNext(reshuffleOnRepeat: false)
        }
        giveUp()
    }

    private func giveUp() {
        stop()
        playerState.currentTime = 0
    }

    private func updateUpcoming() {
        guard current != nil else { return }
        let next = playerState.peekNext().flatMap { failedTrackIDs.contains($0.id) ? nil : $0 }
        guard next?.id != upcoming?.trackID else { return }
        upcoming = next.map { (makeItem($0), $0.id) }
        engine.setNext(upcoming?.item)
    }

    private func makeItem(_ track: Track) -> PlaybackItem {
        itemCount += 1
        return PlaybackItem(id: itemCount, path: track.path)
    }

    private func reportFailure(_ track: Track) {
        failedTrackIDs.insert(track.id)
        if FileManager.default.fileExists(atPath: track.path) {
            let name = track.title ?? URL(fileURLWithPath: track.path).lastPathComponent
            playbackError = "Unable to play \"\(name)\". The audio file could not be read."
        } else {
            playbackError = "File not found: \(track.path)"
        }
    }

    private func resetFailures() {
        failedTrackIDs.removeAll()
        playbackError = nil
    }

    private func stop() {
        current = nil
        upcoming = nil
        engine.stop()
        playerState.isPlaying = false
    }
}

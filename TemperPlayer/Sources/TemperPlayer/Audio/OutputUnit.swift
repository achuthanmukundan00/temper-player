import AudioToolbox
import CTemperPlayer
import Foundation

/// One output device, as the system describes it.
struct OutputDevice: Equatable {
    let id: AudioDeviceID

    static var systemDefault: OutputDevice? {
        var id = AudioDeviceID(kAudioObjectUnknown)
        guard read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, into: &id),
              id != kAudioObjectUnknown else { return nil }
        return OutputDevice(id: id)
    }

    static func named(uid: String) -> OutputDevice? {
        ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
            .map(OutputDevice.init)
            .first { $0.string(kAudioDevicePropertyDeviceUID) == uid }
    }

    var name: String { string(kAudioObjectPropertyName) ?? "Unknown device" }

    var sampleRate: Double {
        var rate = 0.0
        _ = Self.read(id, kAudioDevicePropertyNominalSampleRate, into: &rate)
        return rate
    }

    var channels: Int {
        var address = Self.address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
            .reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    /// Frames between the device's time stamps and the sound leaving it.
    var latency: Int {
        var device: UInt32 = 0
        _ = Self.read(id, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, into: &device)
        var stream: UInt32 = 0
        if let first = Self.ids(id, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput).first {
            _ = Self.read(first, kAudioStreamPropertyLatency, into: &stream)
        }
        return Int(device) + Int(stream)
    }

    /// The default output. Development builds can name another one, so that tests
    /// make no sound.
    static var preferred: OutputDevice? {
        ProcessInfo.processInfo.environment["TEMPERPLAYER_OUTPUT_UID"].flatMap(named(uid:)) ?? systemDefault
    }

    /// What an open output depends on.
    struct Format: Equatable {
        let sampleRate: Double
        let channels: Int
        let latency: Int
    }

    var format: Format { Format(sampleRate: sampleRate, channels: channels, latency: latency) }

    private func string(_ selector: AudioObjectPropertySelector) -> String? {
        var value: Unmanaged<CFString>?
        guard Self.read(id, selector, into: &value) else { return nil }
        return value?.takeRetainedValue() as String?
    }

    static func address(
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func read<T>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, into value: inout T
    ) -> Bool {
        var address = address(selector, scope)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) == noErr
        }
    }

    private static func ids(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> [AudioObjectID] {
        var address = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr ? ids : []
    }
}

/// Plays a stream on one device. It is cheap to throw away and rebuild, which is
/// how every device change is handled.
final class OutputUnit {
    struct Failure: Error, CustomStringConvertible {
        let step: String
        let status: OSStatus
        var description: String { "\(step) failed (\(status))" }
    }

    let device: OutputDevice
    let stream: AudioStream
    let format: OutputDevice.Format
    /// Seconds between a callback's time stamp and the sound being heard.
    let latency: Double
    private(set) var isRunning = false
    private let unit: AudioUnit

    init(device: OutputDevice, stream: AudioStream) throws {
        self.device = device
        self.stream = stream
        format = device.format
        guard format.sampleRate > 0, format.channels > 0 else { throw Failure(step: "Reading the device", status: -1) }
        latency = Double(format.latency) / format.sampleRate

        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { throw Failure(step: "Finding the output unit", status: -1) }
        var created: AudioUnit?
        let status = AudioComponentInstanceNew(component, &created)
        guard status == noErr, let created else { throw Failure(step: "Creating the output unit", status: status) }
        unit = created

        do {
            try set(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, device.id, "Choosing the device")
            try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, AudioStreamBasicDescription(
                mSampleRate: stream.sampleRate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0), "Setting the format")
            // Devices running below 44.1 kHz are converted by the unit.
            try? set(kAudioUnitProperty_RenderQuality, kAudioUnitScope_Global, UInt32(kRenderQuality_Max), "Setting the quality")
            try set(kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, AURenderCallbackStruct(
                inputProc: tp_stream_render, inputProcRefCon: UnsafeMutableRawPointer(stream.pointer)), "Connecting the audio")
            let status = AudioUnitInitialize(unit)
            guard status == noErr else { throw Failure(step: "Opening the device", status: status) }
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
        tp_stream_set_mono(stream.pointer, format.channels == 1)
    }

    deinit {
        stop()
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    func start() throws {
        guard !isRunning else { return }
        let status = AudioOutputUnitStart(unit)
        guard status == noErr else { throw Failure(step: "Starting the device", status: status) }
        isRunning = true
    }

    /// Returns once the last callback has finished.
    func stop() {
        guard isRunning else { return }
        isRunning = false
        AudioOutputUnitStop(unit)
        tp_stream_detach(stream.pointer)
    }

    private func set<T>(_ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ value: T, _ step: String) throws {
        let status = withUnsafeBytes(of: value) {
            AudioUnitSetProperty(unit, property, scope, 0, $0.baseAddress, UInt32($0.count))
        }
        guard status == noErr else { throw Failure(step: step, status: status) }
    }
}

/// Reports anything about the output that calls for reopening it.
final class OutputMonitor {
    private let queue: DispatchQueue
    private let changed: () -> Void
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var watched: OutputDevice?
    private var pending: DispatchWorkItem?

    init(queue: DispatchQueue, changed: @escaping () -> Void) {
        self.queue = queue
        self.changed = changed
        listen(AudioObjectID(kAudioObjectSystemObject), OutputDevice.address(kAudioHardwarePropertyDefaultOutputDevice))
        listen(AudioObjectID(kAudioObjectSystemObject), OutputDevice.address(kAudioHardwarePropertyServiceRestarted))
    }

    deinit { listeners.forEach(remove) }

    func watch(_ device: OutputDevice?) {
        guard device != watched else { return }
        listeners.removeAll { entry in
            guard entry.0 != AudioObjectID(kAudioObjectSystemObject) else { return false }
            remove(entry)
            return true
        }
        watched = device
        guard let device else { return }
        listen(device.id, OutputDevice.address(kAudioDevicePropertyNominalSampleRate))
        listen(device.id, OutputDevice.address(kAudioDevicePropertyDeviceIsAlive))
        listen(device.id, OutputDevice.address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput))
        listen(device.id, OutputDevice.address(kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput))
    }

    private func listen(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) {
        var address = address
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.settle() }
        if AudioObjectAddPropertyListenerBlock(object, &address, queue, block) == noErr {
            listeners.append((object, address, block))
        }
    }

    private func remove(_ entry: (AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)) {
        var address = entry.1
        AudioObjectRemovePropertyListenerBlock(entry.0, &address, queue, entry.2)
    }

    /// Several properties usually change together.
    private func settle() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.changed() }
        pending = work
        queue.asyncAfter(deadline: .now() + 0.1, execute: work)
    }
}

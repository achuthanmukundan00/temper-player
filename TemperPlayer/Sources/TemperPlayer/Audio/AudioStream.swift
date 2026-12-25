import CTemperPlayer
import Foundation
import os

/// Owns a native stream. Whoever still draws or plays from it keeps it alive.
final class AudioStream: @unchecked Sendable {
    let pointer: OpaquePointer
    let sampleRate: Double

    init(sampleRate: Double) {
        guard let pointer = tp_stream_create(sampleRate) else { fatalError("Out of memory") }
        self.pointer = pointer
        self.sampleRate = sampleRate
    }

    deinit { tp_stream_destroy(pointer) }
}

/// Owns the native meters. The display and the engine both use them, so access
/// goes through a lock that the audio thread never touches.
final class AudioMeters: @unchecked Sendable {
    private let pointer: OpaquePointer
    private let lock = NSLock()

    init(sampleRate: Double, continuing other: AudioMeters? = nil) {
        guard let pointer = tp_meters_create(sampleRate) else { fatalError("Out of memory") }
        self.pointer = pointer
        other?.use { tp_meters_inherit(pointer, $0) }
    }

    deinit { tp_meters_destroy(pointer) }

    @discardableResult
    func use<T>(_ body: (OpaquePointer) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(pointer)
    }
}

/// A stretch of the stream that came from one file.
struct Segment: Equatable {
    let item: PlaybackItem
    /// Stream index where it begins, and the time in the file that is there.
    var start: Int64
    let time: Double
    let duration: Double
    /// Stream index where the track itself was started, which seeks keep.
    var program: Int64
}

struct PlaybackItem: Equatable {
    /// Distinguishes two plays of the same file.
    let id: Int
    let path: String
}

/// What is being heard, for anything that draws. A value taken from the engine
/// stays usable even if the output changes meanwhile.
struct Playhead {
    var stream: AudioStream
    var meters: AudioMeters
    var latency = 0.0
    var segments: [Segment] = []
    var isPlaying = false

    /// Stream index heard at a host time in seconds.
    func position(at seconds: Double) -> Double {
        tp_stream_position_at(stream.pointer, seconds - latency)
    }

    func segment(at position: Double) -> Segment? {
        segments.last { Double($0.start) <= position } ?? segments.first
    }

    func time(at position: Double, in segment: Segment) -> Double {
        let time = segment.time + (position - Double(segment.start)) / stream.sampleRate
        return max(0, min(time, segment.duration))
    }
}

enum HostClock {
    /// The clock behind `CACurrentMediaTime` and audio time stamps.
    static var seconds: Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) * 1e-9 }
}

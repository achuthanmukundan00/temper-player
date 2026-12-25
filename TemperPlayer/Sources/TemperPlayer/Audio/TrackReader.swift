import AVFAudio

/// Decodes a file to stereo at the stream's sample rate.
final class TrackReader {
    enum Failure: Error { case unsupported }

    let sampleRate: Double
    let duration: Double
    /// Length in samples at the output rate.
    let length: Int64
    private let file: AVAudioFile
    private let converter: AVAudioConverter?
    private let input: AVAudioPCMBuffer
    private var readError: Error?

    init(path: String, sampleRate: Double) throws {
        file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let format = file.processingFormat
        guard (1...2).contains(format.channelCount), file.length > 0,
              format.sampleRate.isFinite, format.sampleRate > 0,
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else { throw Failure.unsupported }
        self.input = input
        self.sampleRate = sampleRate
        duration = Double(file.length) / format.sampleRate
        length = Int64((duration * sampleRate).rounded())
        if format.sampleRate == sampleRate {
            converter = nil
        } else {
            guard let output = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: format.channelCount),
                  let converter = AVAudioConverter(from: format, to: output) else { throw Failure.unsupported }
            converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
            // Measured: as flat and clean as the maximum, for half the work.
            converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            self.converter = converter
        }
    }

    /// `frame` is in samples at the output rate.
    func seek(to frame: Int64) {
        let source = AVAudioFramePosition((Double(frame) * file.processingFormat.sampleRate / sampleRate).rounded())
        file.framePosition = max(0, min(file.length, source))
        converter?.reset()
    }

    /// The next samples as two channels, or nil at the end.
    func read(_ count: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
        let decoded: AVAudioPCMBuffer?
        if let converter {
            decoded = try convert(with: converter, count: count)
        } else {
            decoded = try readFile(count)
        }
        guard let decoded, decoded.frameLength > 0 else { return nil }
        return decoded
    }

    private func readFile(_ count: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
        guard file.framePosition < file.length else { return nil }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count) else { throw Failure.unsupported }
        try file.read(into: buffer, frameCount: count)
        return buffer
    }

    private func convert(with converter: AVAudioConverter, count: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: count) else { throw Failure.unsupported }
        readError = nil
        var conversionError: NSError?
        let status = converter.convert(to: buffer, error: &conversionError) { [unowned self] _, state in
            guard file.framePosition < file.length else {
                state.pointee = .endOfStream
                return nil
            }
            do {
                try file.read(into: input, frameCount: input.frameCapacity)
            } catch {
                readError = error
                state.pointee = .endOfStream
                return nil
            }
            state.pointee = input.frameLength > 0 ? .haveData : .endOfStream
            return input.frameLength > 0 ? input : nil
        }
        if let readError { throw readError }
        if status == .error { throw conversionError ?? Failure.unsupported }
        return buffer
    }
}

extension AVAudioPCMBuffer {
    /// Left and right, which are the same for mono.
    var stereo: (UnsafePointer<Float>, UnsafePointer<Float>)? {
        guard let data = floatChannelData else { return nil }
        return (UnsafePointer(data[0]), UnsafePointer(data[format.channelCount > 1 ? 1 : 0]))
    }
}

import Foundation

enum MeterModule: String, CaseIterable, Codable, Identifiable {
    case spectrum, spectrogram, waveform, stereo, scope, loudness

    var id: String { rawValue }

    var title: String {
        switch self {
        case .spectrum: return "Spectrum"
        case .spectrogram: return "Spectrogram"
        case .waveform: return "Waveform"
        case .stereo: return "Stereo"
        case .scope: return "Oscilloscope"
        case .loudness: return "Loudness"
        }
    }
}

struct MeterOptions: Codable, Equatable {
    var hidden: Set<MeterModule> = []
    /// Samples per transform. Longer separates low notes, shorter reacts faster.
    var window: Int32 = 8192
    /// Decibels per octave added to the spectrum, so that music looks level.
    var tilt: Float = 4.5
    /// Decibels per second at which the spectrum falls.
    var fall: Float = 45
    /// Plain transform instead of the sharpened one.
    var classicSpectrogram = false
    /// Quietest level the spectrogram shows.
    var floor: Float = -90
    /// Seconds across the scrolling meters.
    var span = 5.0

    var modules: [MeterModule] { MeterModule.allCases.filter { !hidden.contains($0) } }

    static let defaultsKey = "meters.options"

    static func load(from defaults: UserDefaults = .standard) -> MeterOptions {
        defaults.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode(MeterOptions.self, from: $0) } ?? MeterOptions()
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}

/// Musical name of a frequency, such as "A4 +3".
func noteName(_ hz: Double) -> String {
    guard hz > 0, hz.isFinite else { return "" }
    let key = 69 + 12 * log2(hz / 440)
    let nearest = Int(key.rounded())
    let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    let cents = Int(((key - Double(nearest)) * 100).rounded())
    return "\(names[((nearest % 12) + 12) % 12])\(Int((Double(nearest) / 12).rounded(.down)) - 1) \(cents < 0 ? "-" : "+")\(abs(cents))"
}

func frequencyText(_ hz: Double) -> String {
    hz < 1000 ? String(format: "%.1f Hz", hz) : String(format: "%.2f kHz", hz / 1000)
}

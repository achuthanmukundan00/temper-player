import AVFAudio
import CTemperPlayer
import Foundation
import os

/// What a scan of the whole file finds.
struct Analysis {
    /// Raise this when the measurements change, and libraries are scanned again.
    static let version = 1

    let report: tp_report
    let waveform: Waveform

    /// Returns nil when cancelled.
    static func scan(path: String) throws -> Analysis? {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let format = file.processingFormat
        guard let scan = tp_scan_create(format.sampleRate, file.length, Int32(Waveform.count)),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65536) else { throw CocoaError(.fileReadUnknown) }
        defer { tp_scan_destroy(scan) }
        while file.framePosition < file.length {
            if Task.isCancelled { return nil }
            try autoreleasepool { try file.read(into: buffer) }
            guard buffer.frameLength > 0, let (left, right) = buffer.stereo else { break }
            tp_scan_push(scan, left, right, Int32(buffer.frameLength))
        }
        var report = tp_report()
        tp_scan_report(scan, &report)
        let columns = (0..<Waveform.count).map { index in
            var column = tp_column()
            tp_scan_column(scan, Int32(index), &column)
            return column
        }
        return Analysis(report: report, waveform: Waveform(columns: columns))
    }
}

/// Overview of a track for the seek bar.
struct Waveform {
    static let count = 1200
    let id = UUID()
    let columns: [tp_column]

    init(columns: [tp_column]) { self.columns = columns }

    init?(contentsOf url: URL) {
        guard let data = try? Data(contentsOf: url), data.count == Self.count * MemoryLayout<tp_column>.stride else { return nil }
        columns = data.withUnsafeBytes { Array($0.bindMemory(to: tp_column.self)) }
    }

    func write(to url: URL) throws {
        try columns.withUnsafeBytes { Data($0) }.write(to: url, options: .atomic)
    }
}

/// Measures the library in the background, a track or two at a time.
@MainActor
final class LibraryAnalyzer: ObservableObject {
    @Published private(set) var remaining = 0

    nonisolated private static let logger = Logger(subsystem: "com.temperplayer", category: "analysis")
    private let database: Database
    private let artwork: ArtworkStore
    private let directory: URL
    private var pending: [Track] = []
    /// Tracks queued, running or failed, so none is tried twice in a session.
    private var known: Set<String> = []
    private var workers = 0
    private var results: [(id: String, report: tp_report, tags: Tags?)] = []
    private var isSaving = false

    init(database: Database, artwork: ArtworkStore, directory: URL) {
        self.database = database
        self.artwork = artwork
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Queues every track that was not measured by this version yet.
    func update() {
        let new = database.tracks.filter { $0.analysisVersion < Analysis.version && known.insert($0.id).inserted }
        pending += new
        remaining += new.count
        while workers < 2, !pending.isEmpty {
            workers += 1
            Task { await work() }
        }
    }

    /// The overview of a track. It is made on the spot if it does not exist yet.
    func waveform(for track: Track) async -> Waveform? {
        let url = url(for: track.id)
        let path = track.path
        return await withTaskGroup(of: Waveform?.self) { group in
            group.addTask(priority: .userInitiated) {
                if let stored = Waveform(contentsOf: url) { return stored }
                guard let waveform = try? Analysis.scan(path: path)?.waveform else { return nil }
                try? waveform.write(to: url)
                return waveform
            }
            return await group.next() ?? nil
        }
    }

    func forget(_ ids: Set<String>) {
        pending.removeAll { ids.contains($0.id) }
        for id in ids {
            known.remove(id)
            try? FileManager.default.removeItem(at: url(for: id))
        }
    }

    private func url(for id: String) -> URL { directory.appendingPathComponent("\(id).waveform") }

    /// Saves together what arrives within two seconds. Every save refreshes the
    /// whole library, which is too slow to do for each of thousands of tracks.
    private func saveSoon() {
        guard !isSaving else { return }
        isSaving = true
        Task {
            try? await Task.sleep(for: .seconds(pending.isEmpty ? 0.1 : 2))
            isSaving = false
            let batch = results
            results = []
            database.saveAnalyses(batch)
        }
    }

    private func work() async {
        defer { workers -= 1 }
        while !pending.isEmpty {
            let track = pending.removeFirst()
            let url = url(for: track.id)
            let needsTags = track.analysisVersion == 0 && ["flac", "wav"].contains(track.format.lowercased())
            let result = await Task.detached(priority: .utility) { () -> (Analysis, Tags?)? in
                do {
                    guard let analysis = try Analysis.scan(path: track.path) else { return nil }
                    try analysis.waveform.write(to: url)
                    return (analysis, needsTags ? try await Tags.read(from: URL(fileURLWithPath: track.path)) : nil)
                } catch {
                    Self.logger.error("Could not analyze \(track.path, privacy: .private): \(error.localizedDescription)")
                    return nil
                }
            }.value
            remaining = max(0, remaining - 1)
            guard let (analysis, tags) = result else { continue }
            // Earlier versions read no tags from these formats. Only what is
            // still missing is filled in, never something that was edited.
            results.append((track.id, analysis.report, tags))
            saveSoon()
            if let cover = tags?.artwork, !artwork.contains(track.id) {
                await Task.detached { [artwork] in _ = artwork.set(cover, for: [track.id]) }.value
            }
        }
    }
}

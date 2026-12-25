import SwiftUI
import UniformTypeIdentifiers
import AVFoundation
import os

class ImportService: ObservableObject {
    static let shared = ImportService()
    private static let logger = Logger(subsystem: "com.temperplayer", category: "import")

    @MainActor @Published var isImporting = false
    @MainActor @Published var importedCount = 0
    /// Unique supported files to process, excluding tracks already in the library.
    @MainActor @Published var foundCount = 0
    @MainActor @Published var importSummary: String?
    @MainActor @Published var currentFile = ""
    @MainActor private var importTask: Task<Void, Never>?

    let artwork: ArtworkStore

    init(artworkDirectory: URL = LibraryStorage.directory.appendingPathComponent("artwork")) {
        artwork = ArtworkStore(directory: artworkDirectory)
    }

    func artwork(for trackId: String) -> Data? { artwork.data(for: trackId) }

    /// Runs after new tracks were saved.
    @MainActor var onImported: (() -> Void)?

    @MainActor private var database: Database?

    @MainActor func setDatabase(_ db: Database) {
        guard database !== db else { return }
        database = db
        artwork.load()
    }

    func updateArtwork(trackId: String, from url: URL) { batchUpdateArtwork(trackIds: [trackId], from: url) }

    func batchUpdateArtwork(trackIds: [String], from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let saved = (try? Data(contentsOf: url)).map { !$0.isEmpty && artwork.set($0, for: trackIds) } ?? false
        if !saved {
            Task { @MainActor in self.importSummary = "The cover image \"\(url.lastPathComponent)\" could not be saved." }
        }
    }

    private struct PreparedTrack {
        var track: Track
        var artwork: Data?
    }

    private enum ImportError: LocalizedError {
        case invalidAudio
        case unsupportedChannels

        var errorDescription: String? {
            switch self {
            case .invalidAudio: return "The file does not contain readable, playable audio with a valid duration."
            case .unsupportedChannels: return "Only mono and stereo audio are supported. Convert surround audio before importing."
            }
        }
    }

    /// Reads and validates without writing to the library. Runs on the import worker.
    private func readTrack(url: URL) async throws -> PreparedTrack {
        try Task.checkCancellation()
        let path = url.path
        let ext = url.pathExtension.lowercased()
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        guard let fileSize = attrs[.size] as? Int, fileSize > 0 else {
            throw ImportError.invalidAudio
        }

        // AVAudioFile is also the playback backend. Opening an AVAsset alone
        // can accept video-only containers or headers whose audio cannot decode.
        let audioFile = try AVAudioFile(forReading: url)
        let format = audioFile.processingFormat
        guard format.sampleRate.isFinite, format.sampleRate > 0,
              format.sampleRate < Double(Int.max), format.channelCount > 0 else {
            throw ImportError.invalidAudio
        }
        guard format.channelCount <= 2 else { throw ImportError.unsupportedChannels }
        let dur = Double(audioFile.length) / format.sampleRate
        guard dur.isFinite, dur > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024) else {
            throw ImportError.invalidAudio
        }
        try audioFile.read(into: buffer, frameCount: 1024)
        guard buffer.frameLength > 0 else { throw ImportError.invalidAudio }
        try Task.checkCancellation()

        let tags = try await Tags.read(from: url)
        let depth = Int(audioFile.fileFormat.streamDescription.pointee.mBitsPerChannel)
        let track = Track(
            id: path.pathHash, path: path,
            title: tags.title ?? url.deletingPathExtension().lastPathComponent,
            artist: tags.artist, album: tags.album, albumArtist: tags.albumArtist,
            trackNo: tags.trackNo, discNo: tags.discNo, year: tags.year, genre: tags.genre,
            duration: dur, format: ext,
            sampleRate: Int(format.sampleRate),
            // Lossless formats are decoded to a wider type. Their own depth is a flag.
            bitDepth: depth > 0 ? depth : losslessDepth(audioFile.fileFormat),
            channels: Int(format.channelCount), bitrate: estimateBitrate(fileSize: fileSize, duration: dur),
            fileSize: fileSize, dateAdded: Date(), playCount: 0
        )
        return PreparedTrack(track: track, artwork: tags.artwork)
    }

    private func losslessDepth(_ format: AVAudioFormat) -> Int {
        let description = format.streamDescription.pointee
        guard [kAudioFormatFLAC, kAudioFormatAppleLossless].contains(description.mFormatID) else { return 0 }
        return [1: 16, 2: 20, 3: 24, 4: 32][description.mFormatFlags] ?? 0
    }

    /// One serialized, cancellable job for picker, menu and drop imports alike.
    /// A second request is ignored while the current job is running or cancelling.
    @MainActor func importURLs(_ urls: [URL]) {
        guard !isImporting, !urls.isEmpty else { return }
        guard let database else {
            importSummary = "Could not import: the music library is unavailable."
            return
        }
        isImporting = true
        importedCount = 0
        foundCount = 0
        importSummary = nil
        currentFile = "Scanning files…"
        let existingPaths = database.tracks.map(\.path)
        importTask = Task.detached(priority: .userInitiated) { [self] in
            let result = await runImport(urls: urls, existingPaths: existingPaths, database: database)
            await MainActor.run {
                var completedResult = result
                completedResult.wasCancelled = completedResult.wasCancelled || Task.isCancelled
                self.importSummary = completedResult.summary
                self.currentFile = ""
                self.importTask = nil
                self.isImporting = false
            }
        }
    }

    @MainActor func importFolder(url: URL) {
        importURLs([url])
    }

    @MainActor func cancelImport() {
        guard isImporting else { return }
        importTask?.cancel()
        currentFile = "Cancelling…"
        // Keep the job occupied (and scopes open) until its worker actually exits.
    }

    @MainActor func presentImportPanel() {
        guard !isImporting else { return }
        let panel = NSOpenPanel()
        panel.title = "Import Audio"
        panel.message = "Choose audio files or folders. Folders are searched recursively."
        panel.prompt = "Import"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = ImportSelection.supportedExtensions.sorted().compactMap {
            UTType(filenameExtension: $0)
        }
        if panel.runModal() == .OK {
            importURLs(panel.urls)
        }
    }

    private func runImport(urls: [URL], existingPaths: [String], database: Database) async -> ImportResult {
        // Keep the ORIGINAL selections scoped, especially directory roots: child
        // URLs do not carry their parent's security-scoped grant themselves.
        let scopedURLs = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() } }

        let selection = ImportSelection.enumerate(urls, existingPaths: existingPaths) { Task.isCancelled }
        var result = selection.result
        await MainActor.run { self.foundCount = selection.files.count }
        var processedCount = 0
        // Files are read side by side and saved together, so a large import does
        // not refresh the whole library for every song.
        for start in stride(from: 0, to: selection.files.count, by: 8) {
            if Task.isCancelled { break }
            let files = Array(selection.files[start..<min(start + 8, selection.files.count)])
            await MainActor.run {
                if !Task.isCancelled { self.currentFile = files[0].lastPathComponent }
            }
            let batch = await readTracks(files)
            if Task.isCancelled { break }
            let prepared = batch.compactMap { try? $0.get() }
            let failures = await MainActor.run { () -> [String: String]? in
                guard !Task.isCancelled else { return nil }
                let failures = self.save(prepared.map(\.track), to: database)
                self.importedCount += prepared.count - failures.count
                return failures
            }
            // Nothing of this batch was saved.
            guard let failures else { break }
            result.importedCount += prepared.count - failures.count
            for (file, outcome) in zip(files, batch) {
                switch outcome {
                case .success(let item):
                    if let reason = failures[item.track.id] {
                        result.recordFailure(file: file, reason: reason)
                    } else if let data = item.artwork {
                        artwork.set(data, for: [item.track.id])
                    }
                case .failure(let error):
                    Self.logger.warning("Import failed for \(file.path, privacy: .private): \(error.localizedDescription)")
                    result.recordFailure(file: file, reason: error.localizedDescription)
                }
                processedCount += 1
            }
            await MainActor.run { self.onImported?() }
        }
        result.wasCancelled = result.wasCancelled || Task.isCancelled
        result.notProcessedCount = selection.files.count - processedCount
        return result
    }

    /// Reads files side by side and keeps their order.
    private func readTracks(_ files: [URL]) async -> [Result<PreparedTrack, Error>] {
        await withTaskGroup(of: (Int, Result<PreparedTrack, Error>).self) { group in
            for (index, file) in files.enumerated() {
                group.addTask {
                    do { return (index, .success(try await self.readTrack(url: file))) } catch { return (index, .failure(error)) }
                }
            }
            var results: [(Int, Result<PreparedTrack, Error>)] = []
            for await result in group { results.append(result) }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    /// Returns why tracks could not be saved, by track.
    @MainActor private func save(_ tracks: [Track], to database: Database) -> [String: String] {
        guard !tracks.isEmpty, !database.insert(tracks: tracks) else { return [:] }
        // One of them is the problem. Save the others.
        var failures: [String: String] = [:]
        for track in tracks where !database.insert(tracks: [track]) {
            failures[track.id] = database.lastError ?? "The library could not save this track."
        }
        return failures
    }

    private func estimateBitrate(fileSize: Int, duration: Double) -> Int {
        guard duration.isFinite, duration > 0 else { return 0 }
        let bitrate = (Double(fileSize) * 8) / duration
        guard bitrate.isFinite, bitrate < Double(Int.max) else { return 0 }
        return Int(bitrate)
    }
}

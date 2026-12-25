import AppKit
import CryptoKit
import ImageIO
import os

/// Cover images on disk, one file per distinct image. Only what is being shown is
/// kept in memory.
final class ArtworkStore: ObservableObject, @unchecked Sendable {
    /// Changes whenever a cover was added or replaced.
    @MainActor @Published private(set) var revision = 0

    private static let logger = Logger(subsystem: "com.temperplayer", category: "artwork")
    private static let extensions = ["jpg", "png", "gif", "bmp"]
    private let directory: URL
    /// Content hash by track.
    private let index = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
    private let originals = NSCache<NSString, NSData>()
    private let thumbnails = NSCache<NSString, NSImage>()

    init(directory: URL) {
        self.directory = directory
        originals.totalCostLimit = 32 << 20
        thumbnails.totalCostLimit = 64 << 20
    }

    private var indexURL: URL { directory.appendingPathComponent("index.json") }

    func load() {
        if let data = try? Data(contentsOf: indexURL),
           let stored = try? JSONDecoder().decode([String: String].self, from: data) {
            index.withLock { $0 = stored }
        }
        migrateLegacyFiles()
    }

    func contains(_ trackID: String) -> Bool { index.withLock { $0[trackID] != nil } }

    func data(for trackID: String) -> Data? {
        guard let hash = index.withLock({ $0[trackID] }) else { return nil }
        if let cached = originals.object(forKey: hash as NSString) { return cached as Data }
        for ext in Self.extensions {
            if let data = try? Data(contentsOf: directory.appendingPathComponent("\(hash).\(ext)")) {
                originals.setObject(data as NSData, forKey: hash as NSString, cost: data.count)
                return data
            }
        }
        return nil
    }

    /// An image at most `pixels` wide, if it is in memory already.
    func cachedThumbnail(for trackID: String, pixels: Int) -> NSImage? {
        index.withLock { $0[trackID] }.flatMap { thumbnails.object(forKey: "\($0)@\(pixels)" as NSString) }
    }

    func thumbnail(for trackID: String, pixels: Int) async -> NSImage? {
        if let cached = cachedThumbnail(for: trackID, pixels: pixels) { return cached }
        return await Task.detached(priority: .userInitiated) { [self] in
            guard let hash = index.withLock({ $0[trackID] }), let data = data(for: trackID),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: pixels,
                  ] as CFDictionary) else { return nil }
            let result = NSImage(cgImage: image, size: .zero)
            thumbnails.setObject(result, forKey: "\(hash)@\(pixels)" as NSString, cost: image.bytesPerRow * image.height)
            return result
        }.value
    }

    /// Returns false when the cover could not be saved.
    @discardableResult
    func set(_ data: Data, for trackIDs: [String]) -> Bool {
        let hash = Self.hash(data)
        do {
            try persist(data, hash: hash)
        } catch {
            Self.logger.error("Could not save artwork: \(error.localizedDescription)")
            return false
        }
        originals.setObject(data as NSData, forKey: hash as NSString, cost: data.count)
        index.withLock { index in trackIDs.forEach { index[$0] = hash } }
        let saved = saveIndex()
        Task { @MainActor in self.revision += 1 }
        return saved
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func fileExtension(for data: Data) -> String {
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if data.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "gif" }
        if data.starts(with: [0x42, 0x4D]) { return "bmp" }
        return "jpg"
    }

    private func persist(_ data: Data, hash: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("\(hash).\(Self.fileExtension(for: data))")
        guard !FileManager.default.fileExists(atPath: file.path) else { return }
        try data.write(to: file, options: .atomic)
    }

    private func saveIndex() -> Bool {
        // Written under the lock, so an older save never replaces a newer one.
        index.withLock { index in
            do {
                let json = try JSONEncoder().encode(index)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try json.write(to: indexURL, options: .atomic)
                return true
            } catch {
                Self.logger.error("Could not save artwork index: \(error.localizedDescription)")
                return false
            }
        }
    }

    /// The first versions named files after the track instead of the content.
    private func migrateLegacyFiles() {
        guard index.withLock({ $0.isEmpty }),
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        var moved: [URL] = []
        for file in files where Self.extensions.contains(file.pathExtension) {
            let name = file.deletingPathExtension().lastPathComponent
            guard let data = try? Data(contentsOf: file) else { continue }
            let hash = Self.hash(data)
            guard name != hash, (try? persist(data, hash: hash)) != nil else { continue }
            index.withLock { $0[name] = hash }
            moved.append(file)
        }
        // The old files stay until the index that replaces them is safe.
        guard !moved.isEmpty, saveIndex() else { return }
        for file in moved { try? FileManager.default.removeItem(at: file) }
    }
}

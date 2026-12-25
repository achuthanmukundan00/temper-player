import AVFoundation
import AudioToolbox

/// Tags stored in an audio file. Files without a tag leave the field nil.
struct Tags {
    var title: String?
    var artist: String?
    var album: String?
    var albumArtist: String?
    var genre: String?
    var year: Int?
    var trackNo: Int?
    var discNo: Int?
    var artwork: Data?

    static func read(from url: URL) async throws -> Tags {
        var tags = Tags()
        // Read directly first: the system leaves out most fields of these formats
        // and garbles accented letters in WAV.
        switch url.pathExtension.lowercased() {
        case "flac": tags.readFLAC(url)
        case "wav": tags.readWAV(url)
        default: break
        }
        await tags.readAsset(url)
        try Task.checkCancellation()
        tags.readAudioFile(url)
        return tags
    }

    private mutating func readAsset(_ url: URL) async {
        let asset = AVURLAsset(url: url)
        for item in (try? await asset.load(.commonMetadata)) ?? [] {
            guard let key = item.commonKey, let value = try? await item.load(.value) else { continue }
            switch key {
            case .commonKeyTitle: title = title ?? Self.text(value)
            case .commonKeyArtist: artist = artist ?? Self.text(value)
            case .commonKeyAlbumName: album = album ?? Self.text(value)
            case .commonKeyArtwork: artwork = artwork ?? value as? Data
            default: break
            }
        }
        for item in (try? await asset.load(.metadata)) ?? [] {
            guard let value = try? await item.load(.value) else { continue }
            let name = [item.identifier?.rawValue, item.key.map { String(describing: $0) }]
                .compactMap { $0 }.joined(separator: " ").lowercased()
            set(name, Self.text(value), numbers: value as? Data)
        }
    }

    /// `numbers` is the binary form MP4 uses for "track 3 of 12".
    private mutating func set(_ name: String, _ text: String?, numbers: Data? = nil) {
        func has(_ names: String...) -> Bool { names.contains { name.contains($0) } }
        let pair = numbers.flatMap { $0.count >= 4 ? Int($0[$0.startIndex + 2]) << 8 | Int($0[$0.startIndex + 3]) : nil }
        if has("albumartist", "album artist", "aart", "tpe2") {
            albumArtist = albumArtist ?? text
        } else if has("genre", "tcon", "gnre") {
            genre = genre ?? text
        } else if has("tracknumber", "track number", "trkn", "trck") {
            trackNo = trackNo ?? pair ?? Self.leadingNumber(text)
        } else if has("discnumber", "disc number", "disk", "tpos") {
            discNo = discNo ?? pair ?? Self.leadingNumber(text)
        } else if has("year", "date", "©day", "tdrc", "tyer", "%a9day") {
            year = year ?? Self.leadingNumber(text)
        }
    }

    private mutating func readAudioFile(_ url: URL) {
        var file: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &file) == noErr, let file else { return }
        defer { AudioFileClose(file) }
        func value<T>(_ property: AudioFilePropertyID, as type: T.Type) -> T? {
            var size = UInt32(MemoryLayout<Unmanaged<CFTypeRef>?>.size)
            var result: Unmanaged<CFTypeRef>?
            guard AudioFileGetProperty(file, property, &size, &result) == noErr else { return nil }
            return result?.takeRetainedValue() as? T
        }
        if let info = value(kAudioFilePropertyInfoDictionary, as: NSDictionary.self) {
            func text(_ key: String) -> String? { info[key].flatMap(Self.text) }
            title = title ?? text(kAFInfoDictionary_Title)
            artist = artist ?? text(kAFInfoDictionary_Artist)
            album = album ?? text(kAFInfoDictionary_Album)
            genre = genre ?? text(kAFInfoDictionary_Genre)
            trackNo = trackNo ?? Self.leadingNumber(text(kAFInfoDictionary_TrackNumber))
            year = year ?? Self.leadingNumber(text(kAFInfoDictionary_Year) ?? text(kAFInfoDictionary_RecordedDate))
        }
        artwork = artwork ?? value(kAudioFilePropertyAlbumArtwork, as: Data.self)
    }

    /// The INFO list of a RIFF file.
    private mutating func readWAV(_ url: URL) {
        guard let file = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? file.close() }
        guard let riff = try? file.read(upToCount: 12), riff.count == 12, riff.starts(with: Data("RIFF".utf8)) else { return }
        while let header = try? file.read(upToCount: 8), header.count == 8 {
            var bytes = Bytes(header)
            guard let name = bytes.take(4), let length = bytes.number(bigEndian: false),
                  let start = try? file.offset() else { return }
            if name == Data("LIST".utf8), length < 1 << 20, let list = try? file.read(upToCount: length) {
                readInfo(list)
            }
            // Chunks start at even positions.
            guard (try? file.seek(toOffset: start + UInt64(length + length % 2))) != nil else { return }
        }
    }

    private mutating func readInfo(_ list: Data) {
        var bytes = Bytes(list)
        guard bytes.take(4) == Data("INFO".utf8) else { return }
        while let name = bytes.take(4), let length = bytes.number(bigEndian: false), let raw = bytes.take(length) {
            if length % 2 == 1 { _ = bytes.take(1) }
            let content = raw.prefix { $0 != 0 }
            // The format names no encoding. Older programs write Windows text.
            guard let string = String(data: content, encoding: .utf8) ?? String(data: content, encoding: .windowsCP1252),
                  let text = Self.text(string) else { continue }
            switch String(decoding: name, as: UTF8.self) {
            case "INAM": title = title ?? text
            case "IART": artist = artist ?? text
            case "IPRD": album = album ?? text
            case "IGNR": genre = genre ?? text
            case "ICRD": year = year ?? Self.leadingNumber(text)
            case "IPRT", "ITRK": trackNo = trackNo ?? Self.leadingNumber(text)
            default: break
            }
        }
    }

    /// Vorbis comments and pictures.
    private mutating func readFLAC(_ url: URL) {
        guard let file = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? file.close() }
        guard (try? file.read(upToCount: 4)) == Data("fLaC".utf8) else { return }
        while let header = try? file.read(upToCount: 4), header.count == 4 {
            let length = Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
            let kind = header[0] & 0x7F
            if kind == 4 || kind == 6 {
                guard let block = try? file.read(upToCount: length), block.count == length else { return }
                if kind == 4 { readComments(Bytes(block)) } else if artwork == nil { readPicture(Bytes(block)) }
            } else {
                guard let at = try? file.offset(), (try? file.seek(toOffset: at + UInt64(length))) != nil else { return }
            }
            if header[0] & 0x80 != 0 { return }
        }
    }

    private mutating func readComments(_ input: Bytes) {
        var bytes = input
        guard let vendor = bytes.number(bigEndian: false), bytes.take(vendor) != nil,
              let count = bytes.number(bigEndian: false) else { return }
        for _ in 0..<count {
            guard let length = bytes.number(bigEndian: false), let raw = bytes.take(length) else { return }
            let parts = String(decoding: raw, as: UTF8.self).split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2, let text = Self.text(parts[1]) else { continue }
            switch parts[0].lowercased() {
            case "title": title = title ?? text
            case "artist": artist = artist ?? text
            case "album": album = album ?? text
            case let name: set(name, text)
            }
        }
    }

    private mutating func readPicture(_ input: Bytes) {
        var bytes = input
        guard bytes.number() != nil, let mime = bytes.number(), bytes.take(mime) != nil,
              let description = bytes.number(), bytes.take(description) != nil,
              bytes.take(16) != nil, let length = bytes.number() else { return }
        artwork = bytes.take(length)
    }

    /// Reads forward and returns nil at the first length that does not fit.
    private struct Bytes {
        private var rest: Data
        init(_ data: Data) { rest = data }

        mutating func take(_ count: Int) -> Data? {
            guard count >= 0, count <= rest.count else { return nil }
            defer { rest = rest.dropFirst(count) }
            return Data(rest.prefix(count))
        }

        mutating func number(bigEndian: Bool = true) -> Int? {
            take(4).map { ($0 as Data).enumerated().reduce(0) { $0 | Int($1.element) << (8 * (bigEndian ? 3 - $1.offset : $1.offset)) } }
        }
    }

    private static func text(_ value: Any) -> String? {
        let text = (value as? String) ?? (value as? NSNumber)?.stringValue
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    private static func leadingNumber(_ text: String?) -> Int? {
        text?.split { !$0.isNumber }.first.flatMap { Int($0) }
    }
}

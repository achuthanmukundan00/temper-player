import CTemperPlayer
import Foundation
import SQLite3
import XCTest
@testable import TemperPlayer

final class AnalysisTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("TemperAnalysisTests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testAnalysisFillsGapsButKeepsEdits() {
        let database = Database(databaseURL: directory.appendingPathComponent("library.db"))
        for (id, title, artist) in [("plain", "plain", nil), ("edited", "My Title", "My Artist")] as [(String, String, String?)] {
            database.insert(track: Track(id: id, path: "/Music/\(id).flac", title: title, artist: artist, duration: 1, format: "flac",
                                         sampleRate: 44100, bitDepth: 16, channels: 2, bitrate: 1, fileSize: 1, dateAdded: Date(), playCount: 0))
        }
        var report = tp_report()
        report.integrated = -14
        report.true_peak = -.infinity
        var tags = Tags()
        tags.title = "Tag Title"
        tags.artist = "Tag Artist"
        tags.album = "Tag Album"
        database.saveAnalyses([("plain", report, tags), ("edited", report, tags), ("gone", report, tags)])

        let tracks = Dictionary(uniqueKeysWithValues: database.tracks.map { ($0.id, $0) })
        XCTAssertNil(database.lastError)
        XCTAssertEqual(tracks["plain"]?.title, "Tag Title")
        XCTAssertEqual(tracks["plain"]?.artist, "Tag Artist")
        XCTAssertEqual(tracks["edited"]?.title, "My Title")
        XCTAssertEqual(tracks["edited"]?.artist, "My Artist")
        XCTAssertEqual(tracks["edited"]?.album, "Tag Album")
        XCTAssertEqual(tracks["edited"]?.lufs, -14)
        XCTAssertNil(tracks["edited"]?.truePeak)
        XCTAssertEqual(tracks["edited"]?.analysisVersion, Analysis.version)
        XCTAssertEqual(tracks.count, 2)
    }

    func testLibraryFromEarlierVersionGainsColumns() throws {
        let file = directory.appendingPathComponent("library.db")
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &handle), SQLITE_OK)
        let sql = """
          CREATE TABLE tracks (id TEXT PRIMARY KEY, path TEXT NOT NULL, title TEXT, artist TEXT, album TEXT, album_artist TEXT,
            track_no INTEGER, disc_no INTEGER, year INTEGER, genre TEXT, duration REAL, format TEXT, sample_rate INTEGER,
            bit_depth INTEGER, channels INTEGER, bitrate INTEGER, file_size INTEGER, date_added TEXT NOT NULL, last_played TEXT,
            play_count INTEGER DEFAULT 0, artwork_path TEXT, dc_offset REAL, lufs REAL, true_peak REAL, dynamic_range REAL, phase_correlation REAL);
          INSERT INTO tracks (id, path, title, date_added, play_count) VALUES ('old', '/Music/old.wav', 'Old', '2026-01-01T00:00:00.000Z', 7);
          """
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)

        let database = Database(databaseURL: file)
        XCTAssertNil(database.lastError)
        XCTAssertEqual(database.tracks.first?.title, "Old")
        XCTAssertEqual(database.tracks.first?.playCount, 7)
        XCTAssertEqual(database.tracks.first?.analysisVersion, 0)
        // Opening it again must not try to add them twice.
        XCTAssertNil(Database(databaseURL: file).lastError)
    }

    func testScanMeasuresLevelAndDrawsWaveform() throws {
        let file = directory.appendingPathComponent("tone.wav")
        // A stereo 997 Hz tone at -20 dBFS measures -20.0 LUFS.
        let samples = (0..<48000 * 4).flatMap { i -> [Int16] in
            let value = Int16((0.1 * sin(2 * .pi * 997 * Double(i) / 48000) * 32767).rounded())
            return [value, value]
        }
        try wav(samples, info: []).write(to: file)
        let analysis = try XCTUnwrap(try Analysis.scan(path: file.path))
        XCTAssertEqual(analysis.report.integrated, -20, accuracy: 0.1)
        XCTAssertEqual(analysis.report.true_peak, -20, accuracy: 0.1)
        XCTAssertEqual(analysis.waveform.columns.count, Waveform.count)
        XCTAssertEqual(analysis.waveform.columns[600].highest, 0.1, accuracy: 0.002)

        let stored = directory.appendingPathComponent("tone.waveform")
        try analysis.waveform.write(to: stored)
        XCTAssertEqual(Waveform(contentsOf: stored)?.columns[600].highest, analysis.waveform.columns[600].highest)
        try Data([1, 2, 3]).write(to: stored)
        XCTAssertNil(Waveform(contentsOf: stored))
    }

    func testWAVTagsKeepAccents() async throws {
        let file = directory.appendingPathComponent("tags.wav")
        let info: [(String, Data)] = [("INAM", Data("Tïtle".utf8)), ("IART", Data([0x4D, 0xFC, 0x6C, 0x6C, 0x65, 0x72, 0])),
                                      ("IPRD", Data("Album".utf8)), ("ICRD", Data("2019-03-01".utf8)), ("ITRK", Data("3/12".utf8))]
        try wav([0, 0, 0, 0], info: info).write(to: file)
        let tags = try await Tags.read(from: file)
        XCTAssertEqual(tags.title, "Tïtle")
        // Windows text, as older programs write it.
        XCTAssertEqual(tags.artist, "Müller")
        XCTAssertEqual(tags.album, "Album")
        XCTAssertEqual(tags.year, 2019)
        XCTAssertEqual(tags.trackNo, 3)
    }

    func testFLACTagsAndDamagedLengths() async throws {
        func little(_ n: Int) -> Data { withUnsafeBytes(of: UInt32(n).littleEndian) { Data($0) } }
        func comments(_ entries: [String], claimed: Int? = nil) -> Data {
            var body = little(0) + little(claimed ?? entries.count)
            for entry in entries { body += little(entry.utf8.count) + Data(entry.utf8) }
            return Data("fLaC".utf8) + Data([0x84, 0, UInt8(body.count >> 8), UInt8(body.count & 255)]) + body
        }
        let file = directory.appendingPathComponent("tags.flac")
        try comments(["TITLE=音楽", "ALBUMARTIST=Various", "TRACKNUMBER=07", "DISCNUMBER=2", "DATE=1999"]).write(to: file)
        let tags = try await Tags.read(from: file)
        XCTAssertEqual(tags.title, "音楽")
        XCTAssertEqual(tags.albumArtist, "Various")
        XCTAssertEqual(tags.trackNo, 7)
        XCTAssertEqual(tags.discNo, 2)
        XCTAssertEqual(tags.year, 1999)

        try comments(["TITLE=Kept"], claimed: 0x7FFFFFFF).write(to: file)
        let damaged = try await Tags.read(from: file)
        XCTAssertEqual(damaged.title, "Kept")
    }

    private func wav(_ samples: [Int16], info: [(String, Data)]) -> Data {
        func little<T: FixedWidthInteger>(_ n: T) -> Data { withUnsafeBytes(of: n.littleEndian) { Data($0) } }
        func chunk(_ name: String, _ body: Data) -> Data {
            Data(name.utf8) + little(UInt32(body.count)) + body + (body.count % 2 == 1 ? Data([0]) : Data())
        }
        var body = Data("WAVE".utf8)
        body += chunk("fmt ", little(UInt16(1)) + little(UInt16(2)) + little(UInt32(48000)) + little(UInt32(192000)) + little(UInt16(4)) + little(UInt16(16)))
        if !info.isEmpty { body += chunk("LIST", info.reduce(Data("INFO".utf8)) { $0 + chunk($1.0, $1.1) }) }
        body += chunk("data", samples.withUnsafeBytes { Data($0) })
        return Data("RIFF".utf8) + little(UInt32(body.count)) + body
    }
}

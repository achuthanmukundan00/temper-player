import CTemperPlayer
import Foundation
import XCTest
@testable import TemperPlayer

final class PlaybackTests: XCTestCase {
    private func track(_ id: String) -> Track {
        Track(id: id, path: "/Music/\(id).wav", duration: 60, format: "wav", sampleRate: 44100,
              bitDepth: 16, channels: 2, bitrate: 1411, fileSize: 1024, dateAdded: Date(), playCount: 0)
    }

    func testPeekedTrackIsTheOneThatFollows() {
        let state = PlayerState()
        let tracks = ["a", "b", "c", "d", "e"].map(track)
        state.toggleShuffle()
        state.repeatMode = .all
        state.prepareToPlay(track: tracks[0], context: tracks, title: "Test")
        // Several passes, so the order is shuffled again more than once.
        for _ in 0..<23 {
            let expected = state.peekNext()?.id
            XCTAssertNotNil(expected)
            XCTAssertEqual(state.peekNext()?.id, expected)
            XCTAssertEqual(state.advanceToNext()?.id, expected)
        }
    }

    func testPeekFollowsRepeatModeAndQueueChanges() {
        let state = PlayerState()
        let a = track("a"), b = track("b"), c = track("c")
        XCTAssertNil(state.peekNext())
        state.prepareToPlay(track: a, context: [a, b], title: "Test")
        XCTAssertEqual(state.peekNext()?.id, "b")
        state.enqueueNext(c)
        XCTAssertEqual(state.peekNext()?.id, "c")
        state.repeatMode = .one
        XCTAssertEqual(state.peekNext()?.id, "a")
        state.repeatMode = .off
        state.prepareToPlay(track: b, context: [a, b], title: "Test")
        XCTAssertNil(state.peekNext())
        state.repeatMode = .all
        XCTAssertEqual(state.peekNext()?.id, "a")
    }

    func testVolumeCurve() {
        XCTAssertEqual(PlaybackController.gain(0), 0)
        XCTAssertEqual(PlaybackController.gain(1), 1)
        XCTAssertEqual(20 * log10(PlaybackController.gain(2)), 12.04, accuracy: 0.01)
    }

    func testNoteNames() {
        XCTAssertEqual(noteName(440), "A4 +0")
        XCTAssertEqual(noteName(261.626), "C4 +0")
        XCTAssertEqual(noteName(27.5), "A0 +0")
        XCTAssertEqual(noteName(0), "")
    }

    @MainActor
    func testOverdriveIsOptionalAndNeverSurvivesARestart() throws {
        let name = "TemperPlayerTests-\(UUID())"
        let settings = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { settings.removePersistentDomain(forName: name) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)/library.db")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let library = Database(databaseURL: file)
        func launch() -> (PlaybackController, PlayerState) {
            let state = PlayerState()
            return (PlaybackController(engine: AudioEngine { nil }, library: library, playerState: state, settings: settings), state)
        }
        let (playback, state) = launch()
        playback.setVolume(2)
        XCTAssertEqual(state.volume, 1)
        playback.setOverdrive(true)
        playback.setVolume(1.6)
        XCTAssertEqual(state.volume, 1.6)

        let (again, volume) = launch()
        XCTAssertTrue(again.allowsOverdrive)
        XCTAssertEqual(volume.volume, 1)

        playback.setOverdrive(false)
        XCTAssertEqual(state.volume, 1)
    }
}

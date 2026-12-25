import Combine
import SwiftUI

@main
struct TemperPlayerApp: App {
    @StateObject private var library: Database
    @StateObject private var playerState: PlayerState
    @StateObject private var playback: PlaybackController
    @StateObject private var analyzer: LibraryAnalyzer
    @StateObject private var libraryActions = LibraryActions()
    @AppStorage("interfaceScale") private var uiScale: Double = 1
    private let menuBarController: MenuBarController
    private let nowPlaying: NowPlaying
    private let libraryObserver: AnyCancellable

    init() {
        let library = Database(databaseURL: LibraryStorage.directory.appendingPathComponent("library.db"))
        let playerState = PlayerState()
        let playback = PlaybackController(engine: AudioEngine { OutputDevice.preferred }, library: library, playerState: playerState)
        let importer = ImportService.shared
        importer.setDatabase(library)
        let analyzer = LibraryAnalyzer(database: library, artwork: importer.artwork,
                                       directory: LibraryStorage.directory.appendingPathComponent("waveforms"))
        importer.onImported = { [weak analyzer] in analyzer?.update() }
        analyzer.update()

        _library = StateObject(wrappedValue: library)
        _playerState = StateObject(wrappedValue: playerState)
        _playback = StateObject(wrappedValue: playback)
        _analyzer = StateObject(wrappedValue: analyzer)
        // Not in a view, so it also works while the window is closed.
        var known = Set(library.tracks.map(\.id))
        libraryObserver = library.$tracks.dropFirst().receive(on: DispatchQueue.main).sink { [weak playback, weak analyzer] tracks in
            let ids = Set(tracks.map(\.id))
            MainActor.assumeIsolated {
                playback?.reconcileLibraryTracks()
                let removed = known.subtracting(ids)
                if !removed.isEmpty { analyzer?.forget(removed) }
            }
            known = ids
        }
        nowPlaying = NowPlaying(playerState: playerState, playback: playback, artwork: importer.artwork)
        menuBarController = MenuBarController(playerState: playerState, content: AnyView(
            MenuBarView()
                .environmentObject(playerState).environmentObject(playerState.clock)
                .environmentObject(playback).environmentObject(analyzer)))

        DispatchQueue.main.async {
            NSApp.setActivationPolicy(.regular)
        }
    }

    var body: some Scene {
        Window("TemperPlayer", id: "main") {
            ContentView()
                .environmentObject(library)
                .environmentObject(playerState)
                .environmentObject(playerState.clock)
                .environmentObject(playback)
                .environmentObject(analyzer)
                .environmentObject(libraryActions)
                .environment(\.uiScale, CGFloat(min(2.5, max(0.7, uiScale))))
                .frame(minWidth: 260, minHeight: 300)
                .preferredColorScheme(.dark)
                .onAppear {
                    NSApp.setActivationPolicy(.regular)
                    NSApp.activate(ignoringOtherApps: true)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1240, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Import Files or Folders…") {
                    ImportService.shared.presentImportPanel()
                }
                .keyboardShortcut("o", modifiers: .command)
            }
            CommandMenu("Library") {
                Button("New Playlist…") { libraryActions.requestPlaylist([]) }
                    .keyboardShortcut("n", modifiers: .command)
                Button("Manage Library…") { libraryActions.presentManager() }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                Button("Show Queue…") { libraryActions.presentQueue() }
                    .keyboardShortcut("j", modifiers: [.command, .shift])
            }
            CommandMenu("Playback") {
                Button(playerState.isPlaying ? "Pause" : "Play") { playback.togglePlayPause() }
                Button("Previous Track") { playback.previous() }
                Button("Next Track") { playback.next() }
                Divider()
                Button(playerState.isShuffled ? "Turn Shuffle Off" : "Turn Shuffle On") { playback.toggleShuffle() }
                Button("Cycle Repeat Mode") { playback.cycleRepeatMode() }
                Divider()
                Button("Volume Up") { playback.setVolume(playerState.volume + 0.05) }
                    .keyboardShortcut(.upArrow, modifiers: .command)
                Button("Volume Down") { playback.setVolume(playerState.volume - 0.05) }
                    .keyboardShortcut(.downArrow, modifiers: .command)
                Toggle("Allow Volume Up to 200%", isOn: Binding(get: { playback.allowsOverdrive }, set: { playback.setOverdrive($0) }))
                Divider()
                Button("Pitch Up a Semitone") { playback.setPitchShift(playerState.pitchShift + 100) }
                    .keyboardShortcut("]", modifiers: .command)
                Button("Pitch Down a Semitone") { playback.setPitchShift(playerState.pitchShift - 100) }
                    .keyboardShortcut("[", modifiers: .command)
                Button("Reset Pitch") { playback.setPitchShift(0) }
                    .keyboardShortcut("\\", modifiers: .command)
            }
            CommandGroup(after: .toolbar) {
                ForEach(Array(Mode.allCases.enumerated()), id: \.element) { index, mode in
                    Button(mode.title) { libraryActions.mode = mode }
                        .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                }
                Divider()
                Button("Zoom In") { uiScale = min(2.5, uiScale + 0.1) }
                    .keyboardShortcut("=", modifiers: .command)
                Button("Zoom Out") { uiScale = max(0.7, uiScale - 0.1) }
                    .keyboardShortcut("-", modifiers: .command)
                Button("Reset Zoom") { uiScale = 1 }
                    .keyboardShortcut("0", modifiers: .command)
            }
        }
    }
}

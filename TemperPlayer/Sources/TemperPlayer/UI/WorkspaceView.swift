import SwiftUI

struct WorkspaceView: View {
    @EnvironmentObject var playerState: PlayerState
    @Environment(\.uiScale) private var uiScale
    @Binding var activeMode: Mode
    let availableHeight: CGFloat
    @State private var searchText = ""
    @FocusState private var searchFocused: Bool
    @AppStorage("meters.height") private var meterHeight = 320.0
    @State private var heightAtDragStart: Double?

    private var searchable: Bool { [.files, .playlists, .library].contains(activeMode) }
    private var deckHeight: CGFloat { min(max(110, meterHeight), max(110, availableHeight - 170)) }

    var body: some View {
        VStack(spacing: 0) {
            if activeMode != .analyze {
                header
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
                divider
                MeterDeckView().frame(height: deckHeight)
            } else {
                MeterDeckView().padding(.top, 26)
            }
        }
        .background(Color.black)
        .background(Group {
            Button("") { focusSearch() }.keyboardShortcut("f", modifiers: .command)
            Button("") {
                searchText = ""
                searchFocused = false
            }
            .keyboardShortcut(.escape, modifiers: [])
            .disabled(!searchFocused && searchText.isEmpty)
        }.hidden())
        .onAppear {
            DispatchQueue.main.async {
                searchFocused = false
                NSApp.keyWindow?.makeFirstResponder(nil)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text(activeMode.title).font(.system(size: 16 * uiScale, weight: .bold)).foregroundStyle(Theme.text)
            Spacer()
            if searchable {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Theme.tertiary)
                    TextField("Search", text: $searchText).textFieldStyle(.plain).focused($searchFocused)
                        .accessibilityLabel("Search music")
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(Theme.tertiary).accessibilityLabel("Clear search")
                    }
                }
                .font(.system(size: 13 * uiScale))
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                .frame(maxWidth: 240 * uiScale)
                .help("Search by title, artist, album or file (⌘F)")
            }
        }
        .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 6)
    }

    @ViewBuilder private var content: some View {
        switch activeMode {
        case .playlists: PlaylistListView(searchText: $searchText)
        case .library: LibraryBrowserView(searchText: searchText)
        case .tag: MetadataEditorView()
        default: FileTreeView(searchText: searchText)
        }
    }

    private var divider: some View {
        Rectangle().fill(Theme.line).frame(height: 1)
            .overlay { Capsule().fill(Theme.faint).frame(width: 36, height: 3) }
            .frame(height: 9)
            .contentShape(Rectangle())
            .onHover { $0 ? NSCursor.resizeUpDown.push() : NSCursor.pop() }
            .gesture(DragGesture(coordinateSpace: .global)
                .onChanged { value in
                    let start = heightAtDragStart ?? deckHeight
                    heightAtDragStart = start
                    meterHeight = min(max(110, start - value.translation.height), max(110, availableHeight - 170))
                }
                .onEnded { _ in heightAtDragStart = nil })
            .help("Drag to resize the meters")
            .accessibilityHidden(true)
    }

    private func focusSearch() {
        if !searchable { activeMode = .files }
        DispatchQueue.main.async { searchFocused = true }
    }
}

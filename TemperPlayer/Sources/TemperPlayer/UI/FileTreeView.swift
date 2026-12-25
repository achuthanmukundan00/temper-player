import SwiftUI

struct FileTreeView: View {
    @EnvironmentObject var library: Database
    @EnvironmentObject var playerState: PlayerState
    @EnvironmentObject var playback: PlaybackController
    @EnvironmentObject var actions: LibraryActions
    @Environment(\.uiScale) var uiScale
    let searchText: String
    @AppStorage("librarySort") private var sortName = LibrarySort.dateAdded.rawValue
    @AppStorage("librarySortAscending") private var ascending = true
    @State private var selectionAnchor: String?

    /// Kept, because sorting a large library for every redraw makes scrolling stutter.
    @State private var filteredTracks: [Track] = []

    private func refresh() {
        filteredTracks = LibraryQuery.sorted(LibraryQuery.filter(library.tracks, search: searchText),
                                             by: LibrarySort(rawValue: sortName) ?? .dateAdded, ascending: ascending)
    }

    private var selectedTracks: [Track] {
        filteredTracks.filter { playerState.selectedTrackIds.contains($0.id) }
    }

    var body: some View {
        GeometryReader { geo in
            let layout = FileTableLayout(width: geo.size.width, uiScale: uiScale)
            let queued = Set(playerState.upcomingQueue.map(\.id))
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Menu {
                        Picker("Sort by", selection: $sortName) {
                            ForEach(LibrarySort.allCases) { sort in Text(sort.rawValue).tag(sort.rawValue) }
                        }
                        Toggle("Reverse Order", isOn: Binding(get: { !ascending }, set: { ascending = !$0 }))
                    } label: { Label("Sort", systemImage: "arrow.up.arrow.down") }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    Text("\(filteredTracks.count) tracks").foregroundStyle(.secondary)
                    Spacer()
                    if !selectedTracks.isEmpty {
                        Text("\(selectedTracks.count) selected").foregroundStyle(.secondary)
                        Menu("Actions") {
                            TrackActionsMenu(tracks: selectedTracks, context: filteredTracks, title: "Library")
                        }
                        .menuStyle(.borderlessButton).fixedSize()
                        Button { actions.requestRemoval(selectedTracks) } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.plain)
                        .help("Remove selected tracks from the library (keeps audio files)")
                        .accessibilityLabel("Remove selected tracks from library")
                    }
                }
                .font(.system(size: 12.5 * uiScale))
                .padding(.horizontal, 12 * uiScale)
                .padding(.vertical, 7 * uiScale)
                FileTableHeader(layout: layout)

                if filteredTracks.isEmpty {
                    LibraryEmptyState(isSearching: !library.tracks.isEmpty)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(filteredTracks.enumerated()), id: \.element.id) { idx, track in
                                    FileTreeRow(
                                        track: track, index: idx,
                                        isPlaying: playerState.currentTrack?.id == track.id,
                                        isQueued: queued.contains(track.id),
                                        isSelected: playerState.selectedTrackIds.contains(track.id), layout: layout
                                    )
                                    .id(track.id)
                                    .onTapGesture(count: 2) { playTrack(track) }
                                    .onTapGesture { select(track) }
                                    .contextMenu {
                                        TrackActionsMenu(
                                            tracks: playerState.selectedTrackIds.contains(track.id) ? selectedTracks : [track],
                                            context: filteredTracks, title: searchText.isEmpty ? "Library" : "Search"
                                        )
                                    }
                                    .accessibilityElement(children: .combine)
                                    .accessibilityAddTraits(playerState.selectedTrackIds.contains(track.id) ? .isSelected : [])
                                    .accessibilityAction(named: "Play") { playTrack(track) }
                                    .accessibilityAction(named: "Remove from Library") { actions.requestRemoval([track]) }
                                }
                            }
                            .padding(.vertical, 3 * uiScale)
                        }
                        .onChange(of: playerState.selectedTrackId) { _, id in
                            if let id { proxy.scrollTo(id) }
                        }
                    }
                }
            }
        }
        .font(.system(size: 12.5 * uiScale))
        .onAppear {
            refresh()
            playerState.setVisibleTracks(filteredTracks)
        }
        .onChange(of: library.tracks) { refresh() }
        .onChange(of: [searchText, sortName, "\(ascending)"]) { refresh() }
        .onChange(of: filteredTracks.map(\.id)) { _, ids in
            playerState.setVisibleTracks(filteredTracks)
            playerState.selectedTrackIds.formIntersection(ids)
            if let selectionAnchor, !ids.contains(selectionAnchor) { self.selectionAnchor = nil }
        }
        .onDeleteCommand { actions.requestRemoval(selectedTracks) }
    }

    private func select(_ track: Track) {
        let modifiers = NSEvent.modifierFlags
        let ids = LibraryQuery.selection(clicked: track.id, visibleIDs: filteredTracks.map(\.id),
                                         selected: playerState.selectedTrackIds, anchor: selectionAnchor,
                                         command: modifiers.contains(.command), shift: modifiers.contains(.shift))
        playerState.selectedTrackId = ids.contains(track.id) ? track.id : filteredTracks.first { ids.contains($0.id) }?.id
        playerState.selectedTrackIds = ids
        if !modifiers.contains(.shift) { selectionAnchor = track.id }
    }

    private func playTrack(_ track: Track) {
        playback.play(track: track, context: filteredTracks, title: searchText.isEmpty ? "Library" : "Search")
    }
}

struct FileTableLayout {
    let width: CGFloat
    let uiScale: CGFloat

    var spacing: CGFloat { 8 * uiScale }
    var iconWidth: CGFloat { 16 * uiScale }
    var artistWidth: CGFloat { max(90 * uiScale, width * 0.2) }
    var albumWidth: CGFloat { max(90 * uiScale, width * 0.2) }
    var formatWidth: CGFloat { 42 * uiScale }
    var durationWidth: CGFloat { 52 * uiScale }
    var horizontalPadding: CGFloat { 10 * uiScale }
    var showArtist: Bool { width >= 420 * uiScale }
    var showAlbum: Bool { width >= 580 * uiScale }
    var showFormat: Bool { width >= 680 * uiScale }
    var rowFontSize: CGFloat { 13 * uiScale }
    var subFontSize: CGFloat { 11 * uiScale }
}

private struct FileTableHeader: View {
    let layout: FileTableLayout

    var body: some View {
        HStack(spacing: layout.spacing) {
            Text("").frame(width: layout.iconWidth)
            Text("TITLE")
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
            if layout.showArtist {
                Text("ARTIST").frame(width: layout.artistWidth, alignment: .leading)
            }
            if layout.showAlbum {
                Text("ALBUM").frame(width: layout.albumWidth, alignment: .leading)
            }
            if layout.showFormat {
                Text("TYPE").frame(width: layout.formatWidth, alignment: .leading)
            }
            Text("TIME").frame(width: layout.durationWidth, alignment: .trailing)
        }
        .font(.system(size: 10.5 * layout.uiScale, weight: .medium))
        .foregroundColor(Theme.tertiary)
        .padding(.horizontal, layout.horizontalPadding)
        .padding(.vertical, 5 * layout.uiScale)
        .background(Color(white: 0.025))
        .overlay(Rectangle().fill(Color(white: 0.06)).frame(height: 1), alignment: .bottom)
    }
}

struct FileTreeRow: View {
    let track: Track
    let index: Int
    let isPlaying: Bool
    let isQueued: Bool
    let isSelected: Bool
    let layout: FileTableLayout
    @State private var isHovered = false

    private var rowBg: Color {
        if isSelected { return Theme.selection }
        if isPlaying { return Theme.playing }
        if isHovered { return Color.white.opacity(0.09) }
        return index.isMultiple(of: 2) ? Color(white: 0.035) : Color(white: 0.048)
    }

    var body: some View {
        HStack(spacing: layout.spacing) {
            Image(systemName: isPlaying ? "speaker.wave.2.fill" : isQueued ? "text.badge.plus" : "music.note")
                .font(.system(size: 10 * layout.uiScale))
                .foregroundStyle(isPlaying || isQueued ? Theme.accent : Theme.faint)
                .frame(width: layout.iconWidth)
                .accessibilityLabel(isPlaying ? "Playing" : isQueued ? "In queue" : "")

            VStack(alignment: .leading, spacing: 1 * layout.uiScale) {
                Text(track.displayTitle)
                    .foregroundStyle(isPlaying ? Theme.accent : Theme.text)
                    .lineLimit(1)
                if !layout.showArtist {
                    Text(track.artist ?? "Unknown Artist")
                        .font(.system(size: layout.subFontSize)).foregroundStyle(Theme.tertiary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)

            if layout.showArtist {
                Text(track.artist ?? "Unknown Artist")
                    .foregroundColor(Theme.secondary)
                    .lineLimit(1)
                    .frame(width: layout.artistWidth, alignment: .leading)
            }

            if layout.showAlbum {
                Text(track.album ?? "Unknown Album")
                    .foregroundColor(Theme.tertiary)
                    .lineLimit(1)
                    .frame(width: layout.albumWidth, alignment: .leading)
            }

            if layout.showFormat {
                Text(track.format.uppercased())
                    .foregroundColor(Theme.tertiary)
                    .frame(width: layout.formatWidth, alignment: .leading)
            }

            Text(track.formattedDuration)
                .foregroundColor(Theme.tertiary)
                .font(.system(size: layout.rowFontSize))
                .frame(width: layout.durationWidth, alignment: .trailing)
        }
        .font(.system(size: layout.rowFontSize))
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .padding(.vertical, 6 * layout.uiScale)
        .padding(.horizontal, layout.horizontalPadding)
        .background(rowBg)
        .onHover { isHovered = $0 }
    }
}

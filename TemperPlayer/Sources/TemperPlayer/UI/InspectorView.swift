import SwiftUI

/// Details of the selected track, or of the one playing when nothing is selected.
struct InspectorView: View {
    @EnvironmentObject var library: Database
    @EnvironmentObject var playerState: PlayerState
    @EnvironmentObject var playback: PlaybackController
    @EnvironmentObject var actions: LibraryActions
    @Environment(\.uiScale) private var uiScale
    let edit: () -> Void

    private var selected: [Track] {
        guard !playerState.selectedTrackIds.isEmpty else { return [] }
        return library.tracks.filter { playerState.selectedTrackIds.contains($0.id) }
    }

    var body: some View {
        let selected = selected
        ScrollView {
            VStack(alignment: .leading, spacing: 16 * uiScale) {
                if selected.count > 1 {
                    heading("\(selected.count) Tracks Selected")
                    row("Length", timeText(selected.reduce(0) { $0 + $1.duration }))
                    row("Size", ByteCountFormatter.string(fromByteCount: selected.reduce(0) { $0 + Int64($1.fileSize) }, countStyle: .file))
                    Button("Edit Info…", action: edit)
                    Button("Choose Cover…") { chooseCover(selected.map(\.id)) }
                } else if let track = selected.first ?? playerState.currentTrack {
                    details(track, isPlaying: track.id == playerState.currentTrack?.id)
                } else {
                    Text("Select a track to see its details.").foregroundStyle(Theme.tertiary)
                }
                Divider()
                upNext
            }
            .padding(14 * uiScale)
        }
        .font(.system(size: 12 * uiScale))
        .background(Theme.panel)
        .overlay(alignment: .leading) { Rectangle().fill(Theme.line).frame(width: 1) }
    }

    @ViewBuilder private func details(_ track: Track, isPlaying: Bool) -> some View {
        heading(isPlaying ? "Now Playing" : "Selected Track")
        HStack(alignment: .top, spacing: 10) {
            ArtworkView(trackID: track.id, size: 76 * uiScale)
                .onTapGesture { chooseCover([track.id]) }
                .help("Click to choose a cover, or drop an image here")
                .dropDestination(for: URL.self) { urls, _ in
                    guard let url = urls.first(where: \.isFileURL) else { return false }
                    ImportService.shared.updateArtwork(trackId: track.id, from: url)
                    return true
                }
            VStack(alignment: .leading, spacing: 3) {
                Text(track.displayTitle).font(.system(size: 14 * uiScale, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(3)
                Text(track.artist ?? "Unknown Artist").foregroundStyle(Theme.secondary).lineLimit(2)
                Text(track.album ?? "Unknown Album").foregroundStyle(Theme.tertiary).lineLimit(2)
                Button("Edit…", action: edit).controlSize(.small)
            }
        }
        VStack(alignment: .leading, spacing: 6 * uiScale) {
            heading("Sound")
            if let value = track.lufs { row("Loudness", String(format: "%.1f LUFS", value)) }
            if let value = track.loudnessRange { row("Range", String(format: "%.1f LU", value)) }
            if let value = track.truePeak { row("True peak", String(format: "%.1f dBTP", value), value > 0 ? Theme.warning : Theme.text) }
            if let value = track.dynamicRange { row("Dynamics", String(format: "%.1f dB", value)) }
            if let value = track.phaseCorrelation { row("Correlation", String(format: "%+.2f", value), value < 0 ? Theme.warning : Theme.text) }
            if let value = track.dcOffset, abs(value) >= 0.1 { row("DC offset", String(format: "%+.2f%%", value), Theme.warning) }
            if track.analysisVersion == 0 { Text("Not measured yet").foregroundStyle(Theme.tertiary) }
        }
        VStack(alignment: .leading, spacing: 6 * uiScale) {
            heading("File")
            row("Format", track.format.uppercased())
            row("Sample rate", String(format: "%g kHz", Double(track.sampleRate) / 1000))
            if track.bitDepth > 0 { row("Bit depth", "\(track.bitDepth)-bit") }
            row("Channels", track.channels == 1 ? "Mono" : "Stereo")
            row("Bit rate", "\(track.bitrate / 1000) kbps")
            row("Length", track.formattedDuration)
            row("Size", ByteCountFormatter.string(fromByteCount: Int64(track.fileSize), countStyle: .file))
            if let genre = track.genre { row("Genre", genre) }
            if let year = track.year { row("Year", String(year)) }
            row("Plays", "\(track.playCount)")
        }
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: track.path)]) }
            .controlSize(.small).help(track.path)
    }

    private var upNext: some View {
        VStack(alignment: .leading, spacing: 8 * uiScale) {
            HStack {
                heading("Up Next")
                Spacer()
                Button("Show All") { actions.presentQueue() }.buttonStyle(.plain).foregroundStyle(Theme.accent)
                    .disabled(playerState.queue.isEmpty)
            }
            let upcoming = playerState.upcomingQueue
            if upcoming.isEmpty { Text("Nothing queued").foregroundStyle(Theme.tertiary) }
            ForEach(Array(upcoming.prefix(6).enumerated()), id: \.offset) { offset, track in
                let index = (playerState.queueIndex ?? -1) + offset + 1
                Button { playback.playQueueItem(at: index) } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(track.displayTitle).foregroundStyle(Theme.text)
                        Text(track.artist ?? "Unknown Artist").font(.system(size: 11 * uiScale)).foregroundStyle(Theme.tertiary)
                    }
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Play \(track.displayTitle)")
                .contextMenu { Button("Remove from Queue") { playback.removeQueueItem(at: index) } }
            }
            if upcoming.count > 6 { Text("and \(upcoming.count - 6) more").foregroundStyle(Theme.tertiary) }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.system(size: 12 * uiScale, weight: .semibold)).foregroundStyle(Theme.tertiary)
    }

    private func row(_ name: String, _ value: String, _ color: Color = Theme.text) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(name).foregroundStyle(Theme.tertiary)
            Spacer(minLength: 8)
            Text(value).foregroundStyle(color).monospacedDigit().lineLimit(1).textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }

    private func chooseCover(_ ids: [String]) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.message = "Choose a cover image. Your audio files are not changed."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        ImportService.shared.batchUpdateArtwork(trackIds: ids, from: url)
    }
}

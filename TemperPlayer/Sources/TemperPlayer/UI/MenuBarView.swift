import SwiftUI

/// The small player in the menu bar.
struct MenuBarView: View {
    @EnvironmentObject var playerState: PlayerState

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                ArtworkView(trackID: playerState.currentTrack?.id, size: 52)
                VStack(alignment: .leading, spacing: 3) {
                    Text(playerState.currentTrack?.displayTitle ?? "Nothing playing").font(.system(size: 13, weight: .semibold))
                    Text(playerState.currentTrack?.artist ?? "Open TemperPlayer to choose music").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            if playerState.currentTrack != nil {
                HStack(spacing: 8) {
                    TimeLabel(showsDuration: false)
                    SeekBar().frame(height: 26)
                    TimeLabel(showsDuration: true)
                }
            }
            HStack {
                TransportButtons(showsModes: false)
                Spacer()
                VolumeControl()
            }
        }
        .padding(14)
        .frame(width: 340)
        .preferredColorScheme(.dark)
    }
}

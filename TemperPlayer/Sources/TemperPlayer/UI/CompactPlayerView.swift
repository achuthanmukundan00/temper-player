import SwiftUI

/// For narrow windows: the cover, the controls and nothing else.
struct CompactPlayerView: View {
    let size: CGSize
    @EnvironmentObject var playerState: PlayerState

    private var small: Bool { size.width < 320 }

    var body: some View {
        VStack(spacing: small ? 8 : 14) {
            Spacer(minLength: 0)
            let cover = min(size.width - 60, size.height - (small ? 215 : 230), 320)
            if cover > 48 { ArtworkView(trackID: playerState.currentTrack?.id, size: cover) }
            VStack(spacing: 3) {
                Text(playerState.currentTrack?.displayTitle ?? "Nothing playing").font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                Text(playerState.currentTrack?.artist ?? "Widen the window to browse your music").font(.system(size: 12)).foregroundStyle(Theme.secondary)
            }
            .lineLimit(1)
            SeekBar().frame(height: 34)
            HStack {
                TimeLabel(showsDuration: false)
                Spacer()
                TimeLabel(showsDuration: true)
            }
            TransportButtons(showsModes: !small)
            if !small {
                HStack(spacing: 14) {
                    PitchControl()
                    VolumeControl()
                }
            }
            Spacer(minLength: 0)
        }
        .environment(\.uiScale, 1)
        .padding(.horizontal, 16).padding(.top, 24).padding(.bottom, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }
}

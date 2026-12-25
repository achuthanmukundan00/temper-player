import AppKit
import Combine
import MediaPlayer

/// Media keys, headphone buttons and the system's Now Playing display.
@MainActor
final class NowPlaying {
    private let playerState: PlayerState
    private let artwork: ArtworkStore
    private var observers: Set<AnyCancellable> = []

    init(playerState: PlayerState, playback: PlaybackController, artwork: ArtworkStore) {
        self.playerState = playerState
        self.artwork = artwork
        let center = MPRemoteCommandCenter.shared()
        func on(_ command: MPRemoteCommand, _ action: @escaping @MainActor (MPRemoteCommandEvent) -> Void) {
            command.addTarget { event in
                DispatchQueue.main.async { MainActor.assumeIsolated { action(event) } }
                return .success
            }
        }
        on(center.playCommand) { [weak playback] _ in playback?.resume() }
        on(center.pauseCommand) { [weak playback] _ in playback?.pause() }
        on(center.togglePlayPauseCommand) { [weak playback] _ in playback?.togglePlayPause() }
        on(center.nextTrackCommand) { [weak playback] _ in playback?.next() }
        on(center.previousTrackCommand) { [weak playback] _ in playback?.previous() }
        on(center.changePlaybackPositionCommand) { [weak playback] event in
            if let event = event as? MPChangePlaybackPositionCommandEvent { playback?.seek(to: event.positionTime) }
        }

        playerState.$currentTrack.map { _ in () }
            .merge(with: playerState.$isPlaying.map { _ in () }, playerState.$duration.map { _ in () })
            .debounce(for: .milliseconds(30), scheduler: DispatchQueue.main)
            .sink { [weak self] in MainActor.assumeIsolated { self?.update() } }
            .store(in: &observers)
        // The system counts on by itself, so it only needs to hear of jumps.
        var last = (time: 0.0, at: 0.0)
        playerState.clock.$time.sink { [weak self] time in
            let now = ProcessInfo.processInfo.systemUptime
            let expected = last.time + (now - last.at)
            last = (time, now)
            if abs(time - expected) > 1 { DispatchQueue.main.async { MainActor.assumeIsolated { self?.update() } } }
        }
        .store(in: &observers)
    }

    private func update() {
        let center = MPNowPlayingInfoCenter.default()
        guard let track = playerState.currentTrack else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.displayTitle,
            MPMediaItemPropertyPlaybackDuration: playerState.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: playerState.currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: playerState.isPlaying ? 1.0 : 0.0,
        ]
        info[MPMediaItemPropertyArtist] = track.artist
        info[MPMediaItemPropertyAlbumTitle] = track.album
        if let image = artwork.cachedThumbnail(for: track.id, pixels: 160) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        center.nowPlayingInfo = info
        center.playbackState = playerState.isPlaying ? .playing : .paused
    }
}

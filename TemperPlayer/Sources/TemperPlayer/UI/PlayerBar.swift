import SwiftUI

/// Everything that controls playback, always in the same place.
struct PlayerBar: View {
    /// Leaves out what does not fit in narrow windows.
    let width: CGFloat
    @EnvironmentObject var playerState: PlayerState
    @EnvironmentObject var playback: PlaybackController
    @EnvironmentObject var actions: LibraryActions
    @Environment(\.uiScale) private var uiScale

    var body: some View {
        VStack(spacing: 6 * uiScale) {
            HStack(spacing: 10) {
                TimeLabel(showsDuration: false)
                SeekBar().frame(height: 38 * uiScale)
                TimeLabel(showsDuration: true)
            }
            HStack(spacing: 12 * uiScale) {
                HStack(spacing: 10 * uiScale) {
                    ArtworkView(trackID: playerState.currentTrack?.id, size: 42 * uiScale)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(playerState.currentTrack?.displayTitle ?? "Nothing playing")
                            .font(.system(size: 13.5 * uiScale, weight: .semibold)).foregroundStyle(Theme.text)
                        Text(subtitle).font(.system(size: 11.5 * uiScale)).foregroundStyle(Theme.secondary)
                    }
                    .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                TransportButtons()
                HStack(spacing: 10 * uiScale) {
                    PitchControl()
                    VolumeControl()
                    if width > 900 * uiScale {
                        IconButton(symbol: "list.bullet", label: "Show Queue (⇧⌘J)") { actions.presentQueue() }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(Theme.panel)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    private var subtitle: String {
        guard let track = playerState.currentTrack else { return "Double-click a track to play it" }
        return [track.artist ?? "Unknown Artist", track.album].compactMap { $0 }.joined(separator: " · ")
    }
}

struct TimeLabel: View {
    let showsDuration: Bool
    @EnvironmentObject var playerState: PlayerState
    @EnvironmentObject var clock: PlaybackClock
    @Environment(\.uiScale) private var uiScale

    var body: some View {
        Text(timeText(showsDuration ? playerState.duration : clock.time))
            .font(.system(size: 12 * uiScale, design: .monospaced))
            .foregroundStyle(Theme.secondary)
            .frame(minWidth: 40 * uiScale, alignment: showsDuration ? .leading : .trailing)
    }
}

struct TransportButtons: View {
    var showsModes = true
    @EnvironmentObject var playerState: PlayerState
    @EnvironmentObject var playback: PlaybackController
    @Environment(\.uiScale) private var uiScale

    var body: some View {
        HStack(spacing: 4 * uiScale) {
            if showsModes {
                IconButton(symbol: "shuffle", label: playerState.isShuffled ? "Shuffle is on" : "Shuffle is off", size: 12, isOn: playerState.isShuffled) { playback.toggleShuffle() }
            }
            IconButton(symbol: "backward.fill", label: "Previous (⌘←)") { playback.previous() }
            Button { playback.togglePlayPause() } label: {
                Image(systemName: playerState.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 16 * uiScale, weight: .semibold))
                    .foregroundStyle(.black)
                    .frame(width: 36 * uiScale, height: 36 * uiScale)
                    .background(Theme.text, in: Circle())
            }
            .buttonStyle(.plain)
            .help(playerState.isPlaying ? "Pause (Space)" : "Play (Space)")
            .accessibilityLabel(playerState.isPlaying ? "Pause" : "Play")
            IconButton(symbol: "forward.fill", label: "Next (⌘→)") { playback.next() }
            if showsModes {
                IconButton(symbol: playerState.repeatMode == .one ? "repeat.1" : "repeat", label: repeatLabel, size: 12, isOn: playerState.repeatMode != .off) { playback.cycleRepeatMode() }
            }
        }
    }

    private var repeatLabel: String {
        switch playerState.repeatMode {
        case .off: return "Repeat is off"
        case .all: return "Repeating the queue"
        case .one: return "Repeating this track"
        }
    }
}

/// Pitch in semitones and cents, with the value always readable.
struct PitchControl: View {
    @EnvironmentObject var playerState: PlayerState
    @EnvironmentObject var playback: PlaybackController
    @State private var showing = false
    @Environment(\.uiScale) private var uiScale

    private var cents: Binding<Double> {
        Binding(get: { Double(playerState.pitchShift) }, set: { playback.setPitchShift(Float($0)) })
    }

    static func text(_ cents: Float) -> String {
        cents == 0 ? "0 st" : String(format: "%+.2f st", cents / 100)
    }

    var body: some View {
        Button { showing.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: "tuningfork")
                Text(Self.text(playerState.pitchShift)).monospacedDigit()
            }
            .font(.system(size: 12 * uiScale))
            .foregroundStyle(playerState.pitchShift == 0 ? Theme.secondary : Theme.accent)
            .padding(.horizontal, 8 * uiScale).padding(.vertical, 6 * uiScale)
            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
            .fixedSize()
        }
        .buttonStyle(.plain)
        .help("Change pitch without changing speed")
        .accessibilityLabel("Pitch").accessibilityValue(Self.text(playerState.pitchShift))
        .popover(isPresented: $showing) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Pitch").font(.headline)
                    Spacer()
                    Text(Self.text(playerState.pitchShift)).font(.body.monospacedDigit())
                }
                Slider(value: cents, in: -1200...1200) { Text("Pitch") }.labelsHidden()
                HStack {
                    Button("−1") { playback.setPitchShift(playerState.pitchShift - 100) }.help("Down a semitone")
                    Button("+1") { playback.setPitchShift(playerState.pitchShift + 100) }.help("Up a semitone")
                    Stepper("Fine (5 cents)", value: cents, in: -1200...1200, step: 5)
                    Spacer()
                    Button("Reset") { playback.setPitchShift(0) }.disabled(playerState.pitchShift == 0)
                }
                Text("Speed stays the same. At 0 the file plays untouched.").font(.caption).foregroundStyle(.secondary)
            }
            .padding(16).frame(width: 330)
        }
    }
}

struct VolumeControl: View {
    @EnvironmentObject var playerState: PlayerState
    @EnvironmentObject var playback: PlaybackController
    @State private var beforeMute: Float = 1
    @State private var limiting: Float = 1
    @Environment(\.uiScale) private var uiScale

    var body: some View {
        let volume = playerState.volume
        HStack(spacing: 4 * uiScale) {
            IconButton(symbol: volume == 0 ? "speaker.slash.fill" : volume > 1 ? "speaker.wave.3.fill" : "speaker.wave.2.fill",
                       label: volume == 0 ? "Unmute" : "Mute", size: 12) {
                if volume > 0 { beforeMute = volume }
                playback.setVolume(volume > 0 ? 0 : beforeMute)
            }
            track(volume)
            Text("\(Int((volume * 100).rounded()))%")
                .font(.system(size: 11.5 * uiScale).monospacedDigit())
                .foregroundStyle(volume > 1 ? Theme.warning : Theme.secondary)
                .frame(width: 38 * uiScale, alignment: .trailing)
        }
        .help(help(volume))
        .contextMenu {
            Toggle("Allow Up to 200%", isOn: Binding(get: { playback.allowsOverdrive }, set: { playback.setOverdrive($0) }))
            Button("Set to 100%") { playback.setVolume(1) }
        }
        .task(id: volume > 1 && playerState.isPlaying) {
            limiting = 1
            while volume > 1, playerState.isPlaying, !Task.isCancelled {
                limiting = playback.engine.takeLowestGain()
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    private func help(_ volume: Float) -> String {
        guard volume > 1 else { return playback.allowsOverdrive ? "Volume, up to 200%" : "Volume. Right-click to allow up to 200%." }
        let boost = String(format: "+%.1f dB", 20 * log10(PlaybackController.gain(volume)))
        return "Boosted by \(boost). A limiter prevents clipping. The mark turns red while it is working."
    }

    private func track(_ volume: Float) -> some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let maximum = CGFloat(playback.maximumVolume)
            let place = width * CGFloat(volume) / maximum
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.16)).frame(height: 4)
                Capsule().fill(volume > 1 ? Theme.warning : Theme.text).frame(width: max(4, place), height: 4)
                if maximum > 1 {
                    // 100%, and the limiter's light.
                    Rectangle().fill(limiting < 0.99 ? .red : Theme.secondary).frame(width: 2, height: 12).offset(x: width / 2 - 1)
                }
                Circle().fill(.white).frame(width: 12, height: 12).offset(x: min(max(0, place - 6), width - 12))
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                let wanted = Float(max(0, min(1, value.location.x / width)) * maximum)
                // Easy to hit exactly.
                playback.setVolume(maximum > 1 && abs(wanted - 1) < 0.05 ? 1 : wanted)
            })
        }
        .frame(width: 96 * uiScale, height: 24 * uiScale)
        .accessibilityElement()
        .accessibilityLabel("Volume")
        .accessibilityValue("\(Int(volume * 100)) percent")
        .accessibilityAdjustableAction { playback.setVolume(volume + ($0 == .increment ? 0.05 : -0.05)) }
    }
}

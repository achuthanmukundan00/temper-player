import CTemperPlayer
import SwiftUI

/// The whole track as a waveform. Click or drag to move in it.
struct SeekBar: View {
    @EnvironmentObject var playerState: PlayerState
    @EnvironmentObject var playback: PlaybackController
    @EnvironmentObject var analyzer: LibraryAnalyzer
    @EnvironmentObject var clock: PlaybackClock
    @State private var waveform: Waveform?
    /// Follows the pointer while dragging. The sound moves on release.
    @State private var dragged: Double?
    @State private var hover: CGFloat?

    private var time: Double { dragged ?? clock.time }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let progress = playerState.duration > 0 ? min(1, time / playerState.duration) : 0
            ZStack(alignment: .leading) {
                WaveformShape(waveform: waveform, bright: false).equatable()
                WaveformShape(waveform: waveform, bright: true).equatable()
                    .mask(alignment: .leading) { Rectangle().frame(width: width * progress) }
                if playerState.currentTrack != nil {
                    Rectangle().fill(.white).frame(width: 1.5).offset(x: width * progress - 0.75)
                }
                if let hover, playerState.currentTrack != nil {
                    Rectangle().fill(.white.opacity(0.4)).frame(width: 1).offset(x: hover)
                    Text(timeText(hover / width * playerState.duration))
                        .font(.system(size: 11).monospacedDigit())
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 4))
                        .fixedSize()
                        .offset(x: min(max(0, hover + 6), max(0, width - 52)), y: -geometry.size.height / 2 + 9)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { dragged = fraction($0.location.x, width) * playerState.duration }
                .onEnded {
                    playback.seek(to: fraction($0.location.x, width) * playerState.duration)
                    dragged = nil
                })
            .onContinuousHover { phase in
                if case .active(let point) = phase { hover = point.x } else { hover = nil }
            }
        }
        .task(id: playerState.currentTrack?.id) {
            waveform = nil
            guard let track = playerState.currentTrack else { return }
            let loaded = await analyzer.waveform(for: track)
            if !Task.isCancelled { waveform = loaded }
        }
        .accessibilityElement()
        .accessibilityLabel("Position")
        .accessibilityValue("\(timeText(clock.time)) of \(timeText(playerState.duration))")
        .accessibilityAdjustableAction { playback.seek(by: $0 == .increment ? 5 : -5) }
    }

    private func fraction(_ x: CGFloat, _ width: CGFloat) -> Double { max(0, min(1, x / max(1, width))) }
}

private struct WaveformShape: View, Equatable {
    let waveform: Waveform?
    let bright: Bool

    static func == (a: Self, b: Self) -> Bool { a.bright == b.bright && a.waveform?.id == b.waveform?.id }

    var body: some View {
        Canvas { context, size in
            guard let waveform else {
                context.fill(Path(CGRect(x: 0, y: size.height / 2 - 1, width: size.width, height: 2)), with: .color(Theme.faint))
                return
            }
            let columns = waveform.columns
            let count = min(columns.count, max(1, Int(size.width / 2)))
            let step = size.width / CGFloat(count)
            let middle = size.height / 2
            for bar in 0..<count {
                let from = bar * columns.count / count
                let part = columns[from..<max(from + 1, (bar + 1) * columns.count / count)]
                let high = min(1, part.map(\.highest).max() ?? 0)
                let low = max(-1, part.map(\.lowest).min() ?? 0)
                let height = max(1, middle * CGFloat(high - low))
                let box = CGRect(x: step * CGFloat(bar), y: middle * CGFloat(1 - high), width: step * 0.75, height: height)
                context.fill(Path(box), with: .color(color(columns[from])))
            }
        }
    }

    private func color(_ column: tp_column) -> Color {
        let band = SIMD3<Double>(Double(column.band.0), Double(column.band.1) * 1.6, Double(column.band.2) * 3)
        let share = band / max(band.max(), 1e-9)
        var mixed = SIMD3<Double>(1, 0.22, 0.2) * share.x
        mixed += SIMD3<Double>(0.2, 0.85, 0.4) * share.y
        mixed += SIMD3<Double>(0.25, 0.5, 1) * share.z
        mixed /= max(1, mixed.max())
        return Color(red: mixed.x, green: mixed.y, blue: mixed.z).opacity(bright ? 1 : 0.38)
    }
}

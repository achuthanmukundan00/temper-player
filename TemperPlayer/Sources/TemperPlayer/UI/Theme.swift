import SwiftUI

/// Black, readable, one accent.
enum Theme {
    static let text = Color(white: 0.93)
    static let secondary = Color(white: 0.72)
    /// The dimmest that small text may be.
    static let tertiary = Color(white: 0.56)
    /// Decoration only.
    static let faint = Color(white: 0.34)
    static let line = Color(white: 0.16)
    static let panel = Color(white: 0.055)
    static let selection = Color(red: 0.17, green: 0.2, blue: 0.3)
    static let playing = Color(red: 0.07, green: 0.13, blue: 0.09)
    static let accent = Color(red: 0.45, green: 0.86, blue: 0.55)
    static let warning = Color(red: 1, green: 0.68, blue: 0.3)
}

func timeText(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "-:--" }
    let total = Int(min(seconds, 1e8))
    let (h, m, s) = (total / 3600, total / 60 % 60, total % 60)
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
}

/// A round-cornered icon button with a visible hover state.
struct IconButton: View {
    let symbol: String
    let label: String
    var size: CGFloat = 14
    var isOn = false
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.uiScale) private var uiScale

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * uiScale, weight: .medium))
                .foregroundStyle(isOn ? Theme.accent : hovering ? Theme.text : Theme.secondary)
                .frame(width: (size + 16) * uiScale, height: (size + 16) * uiScale)
                .background(hovering ? Color.white.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// A cover, or a note when there is none.
struct ArtworkView: View {
    let trackID: String?
    let size: CGFloat
    @ObservedObject private var store = ImportService.shared.artwork
    @State private var image: NSImage?

    private var pixels: Int { size <= 64 ? 160 : 640 }

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                Theme.panel
                Image(systemName: "music.note").font(.system(size: size * 0.36, weight: .light)).foregroundStyle(Theme.faint)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: min(8, size * 0.1)))
        .overlay(RoundedRectangle(cornerRadius: min(8, size * 0.1)).stroke(Theme.line, lineWidth: 1))
        .task(id: "\(trackID ?? "")\(store.revision)\(pixels)") {
            guard let trackID else {
                image = nil
                return
            }
            image = store.cachedThumbnail(for: trackID, pixels: pixels)
            if image == nil { image = await store.thumbnail(for: trackID, pixels: pixels) }
        }
        .accessibilityHidden(true)
    }
}

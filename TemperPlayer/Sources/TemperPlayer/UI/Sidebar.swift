import SwiftUI

enum Mode: String, CaseIterable {
    case files, library, playlists, tag, analyze

    var title: String {
        switch self {
        case .files: return "Tracks"
        case .library: return "Artists & Albums"
        case .playlists: return "Playlists"
        case .tag: return "Edit Info"
        case .analyze: return "Meters"
        }
    }

    var symbol: String {
        switch self {
        case .files: return "music.note.list"
        case .library: return "square.stack"
        case .playlists: return "music.note.house"
        case .tag: return "tag"
        case .analyze: return "waveform"
        }
    }
}

struct Sidebar: View {
    @Binding var activeMode: Mode
    let showsLabels: Bool
    @EnvironmentObject var actions: LibraryActions
    @EnvironmentObject var analyzer: LibraryAnalyzer
    @ObservedObject private var importer = ImportService.shared
    @Environment(\.uiScale) private var uiScale

    var body: some View {
        VStack(alignment: .leading, spacing: 2 * uiScale) {
            ForEach(Mode.allCases, id: \.self) { mode in
                row(mode.title, mode.symbol, isOn: mode == activeMode) { activeMode = mode }
                    .accessibilityAddTraits(mode == activeMode ? .isSelected : [])
            }
            Divider().padding(.vertical, 6)
            row("Import…", "plus") { importer.presentImportPanel() }.disabled(importer.isImporting)
            row("Queue", "list.bullet") { actions.presentQueue() }
            row("Manage Library", "folder.badge.gearshape") { actions.presentManager() }
            Spacer()
            if analyzer.remaining > 0, showsLabels {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Measuring \(analyzer.remaining)").font(.system(size: 11 * uiScale)).foregroundStyle(Theme.tertiary)
                }
                .padding(8)
                .help("Measuring loudness and drawing waveforms in the background")
            }
        }
        .padding(8 * uiScale)
        // Room for the window buttons.
        .padding(.top, 22)
        .frame(width: (showsLabels ? 168 : 52) * uiScale)
        .background(Theme.panel)
        .overlay(alignment: .trailing) { Rectangle().fill(Theme.line).frame(width: 1) }
    }

    private func row(_ title: String, _ symbol: String, isOn: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9 * uiScale) {
                Image(systemName: symbol).frame(width: 20 * uiScale)
                if showsLabels { Text(title).lineLimit(1) }
            }
            .font(.system(size: 13 * uiScale, weight: isOn ? .semibold : .regular))
            .foregroundStyle(isOn ? Theme.text : Theme.secondary)
            .padding(.horizontal, 8 * uiScale).padding(.vertical, 7 * uiScale)
            .frame(maxWidth: .infinity, alignment: showsLabels ? .leading : .center)
            .background(isOn ? Color.white.opacity(0.11) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }
}

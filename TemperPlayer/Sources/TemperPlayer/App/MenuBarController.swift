import AppKit
import SwiftUI
import Combine

final class MenuBarController: NSObject, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var hostingController: NSHostingController<AnyView>!
    private var eventMonitor: Any?
    private var cancellables = Set<AnyCancellable>()

    private let playerState: PlayerState

    init(playerState: PlayerState, content: AnyView) {
        self.playerState = playerState
        hostingController = NSHostingController(rootView: content)
        super.init()
        setup()
        observePlaybackState()
    }

    private func setup() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            // SF Symbol icon sized to match menu bar standard icons
            let image = NSImage(
                systemSymbolName: "play.circle.fill",
                accessibilityDescription: "TemperPlayer"
            )?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .regular))

            button.image = image
            button.imagePosition = .imageOnly
            button.action = #selector(togglePopover)
            button.target = self
        }

        hostingController.sizingOptions = .preferredContentSize
        popover = NSPopover()
        popover.behavior = .applicationDefined
        popover.delegate = self
        popover.contentViewController = hostingController
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            closePopover()
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            // Ensure popover appears above fullscreen apps
            popover.contentViewController?.view.window?.level = .statusBar
            popover.contentViewController?.view.window?.makeKey()

            // Close popover when clicking outside
            if eventMonitor == nil {
                eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                    self?.closePopover()
                }
            }
        }
    }

    private func closePopover() {
        popover.performClose(nil)
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }

    // MARK: - NSPopoverDelegate

    func popoverDidClose(_ notification: Notification) {
        cleanupEventMonitor()
    }

    private func cleanupEventMonitor() {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }

    // MARK: - Playback State Observation

    private func observePlaybackState() {
        playerState.$isPlaying
            .sink { [weak self] isPlaying in
                self?.updateStatusIcon(isPlaying: isPlaying)
            }
            .store(in: &cancellables)
    }

    private func updateStatusIcon(isPlaying: Bool) {
        guard let button = statusItem.button else { return }
        let symbolName = isPlaying ? "play.circle.fill" : "play.circle"
        let image = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: isPlaying ? "Playing" : "Paused"
        )?
        .withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
        button.image = image
    }
}

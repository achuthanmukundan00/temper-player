import SwiftUI

/// Hosts the Metal layer and tells the renderer about size, pointer and visibility.
final class MeterView: NSView {
    private let renderer: MeterRenderer?
    private var occlusion: NSObjectProtocol?

    init(source: @escaping () -> Playhead) {
        renderer = MeterRenderer(source: source)
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Audio meters")
    }

    required init?(coder: NSCoder) { fatalError("Not used") }

    override func makeBackingLayer() -> CALayer { renderer?.layer ?? CALayer() }
    override var isFlipped: Bool { true }

    func apply(_ options: MeterOptions) { renderer?.update { $0.options = options } }
    func wake() { renderer?.wake() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
        occlusion = nil
        guard let window else {
            renderer?.stop()
            return
        }
        occlusion = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.visibilityChanged() }
        }
        resize()
        renderer?.start()
        visibilityChanged()
    }

    private func visibilityChanged() {
        let visible = window?.occlusionState.contains(.visible) ?? false
        renderer?.update { $0.visible = visible }
    }

    override func layout() {
        super.layout()
        resize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        resize()
    }

    private func resize() {
        guard let renderer, let scale = window?.backingScaleFactor, bounds.width >= 1, bounds.height >= 1 else { return }
        renderer.layer.contentsScale = scale
        renderer.layer.drawableSize = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        renderer.update { $0.scale = scale }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        renderer?.update { $0.hover = point }
    }

    override func mouseExited(with event: NSEvent) { renderer?.update { $0.hover = nil } }
}

private struct MeterLayer: NSViewRepresentable {
    let engine: AudioEngine
    let options: MeterOptions
    /// Changes when a paused picture has to be drawn again.
    let revision: Int

    func makeNSView(context: Context) -> MeterView {
        MeterView { [engine] in engine.playhead }
    }

    func updateNSView(_ view: MeterView, context: Context) { view.apply(options) }
}

/// The meters with their options.
struct MeterDeckView: View {
    @EnvironmentObject var playerState: PlayerState
    @EnvironmentObject var playback: PlaybackController
    @State private var options = MeterOptions.load()
    @State private var revision = 0

    var body: some View {
        MeterLayer(engine: playback.engine, options: options, revision: revision)
            .onChange(of: playerState.isPlaying) { revision += 1 }
            .onReceive(playerState.clock.$time) { _ in if !playerState.isPlaying { revision += 1 } }
            .overlay(alignment: .bottomTrailing) { menu.padding(6) }
            .contextMenu { settings }
            .onChange(of: options) { _, options in options.save() }
    }

    private var menu: some View {
        Menu { settings } label: { Image(systemName: "slider.horizontal.3").font(.system(size: 12)) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .padding(5)
            .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 5))
            .help("Meter options")
            .accessibilityLabel("Meter options")
    }

    @ViewBuilder private var settings: some View {
        Section("Show") {
            ForEach(MeterModule.allCases) { module in
                Toggle(module.title, isOn: Binding(
                    get: { !options.hidden.contains(module) },
                    set: { if $0 { options.hidden.remove(module) } else if options.modules.count > 1 { options.hidden.insert(module) } }))
            }
        }
        Section("Spectrum") {
            Picker("Resolution", selection: $options.window) {
                Text("Fast").tag(Int32(2048))
                Text("Balanced").tag(Int32(4096))
                Text("Fine").tag(Int32(8192))
                Text("Finest").tag(Int32(16384))
            }
            Picker("Tilt", selection: $options.tilt) {
                Text("None").tag(Float(0))
                Text("3 dB per octave").tag(Float(3))
                Text("4.5 dB per octave").tag(Float(4.5))
            }
            Picker("Fall", selection: $options.fall) {
                Text("Slow").tag(Float(20))
                Text("Medium").tag(Float(45))
                Text("Fast").tag(Float(120))
            }
        }
        Section("Spectrogram and Waveform") {
            Toggle("Sharpened Spectrogram", isOn: Binding(get: { !options.classicSpectrogram }, set: { options.classicSpectrogram = !$0 }))
            Picker("Quietest Level", selection: $options.floor) {
                ForEach([-60, -75, -90, -110] as [Float], id: \.self) { Text("\(Int($0)) dB").tag($0) }
            }
            Picker("Time Shown", selection: $options.span) {
                ForEach([2.0, 5.0, 10.0], id: \.self) { Text("\(Int($0)) seconds").tag($0) }
            }
        }
    }
}

import AppKit
import CTemperPlayer
import Metal
import QuartzCore
import os
import simd

private let shaders = """
#include <metal_stdlib>
using namespace metal;

struct Vertex { float2 position; float2 glyph; float4 color; };
struct Point { float4 position [[position]]; float2 glyph; float4 color; };

vertex Point shape_vertex(uint id [[vertex_id]], const device Vertex *in [[buffer(0)]], constant float2 &size [[buffer(1)]]) {
    Vertex v = in[id];
    return { float4(v.position.x / size.x * 2 - 1, 1 - v.position.y / size.y * 2, 0, 1), v.glyph, v.color };
}

fragment float4 shape_fragment(Point in [[stage_in]], texture2d<float> glyphs [[texture(0)]]) {
    if (in.glyph.x < 0) return in.color;
    constexpr sampler nearest(coord::pixel, filter::linear);
    return in.color * glyphs.sample(nearest, in.glyph).r;
}

struct Picture { float4 frame; float4 cells; float2 size; float floor; float top; };
struct Cell { float4 position [[position]]; float2 cell; };

vertex Cell picture_vertex(uint id [[vertex_id]], constant Picture &p [[buffer(0)]]) {
    float2 at = float2(id & 1, id >> 1);
    float2 place = p.frame.xy + at * p.frame.zw;
    return { float4(place.x / p.size.x * 2 - 1, 1 - place.y / p.size.y * 2, 0, 1), mix(p.cells.xy, p.cells.zw, at) };
}

static float3 hue(float t) {
    float3 bass = float3(1, .22, .2), middle = float3(.2, .85, .4), treble = float3(.25, .5, 1);
    return t < .55 ? mix(bass, middle, smoothstep(.2, .55, t)) : mix(middle, treble, smoothstep(.55, .88, t));
}

fragment float4 picture_fragment(Cell in [[stage_in]], constant Picture &p [[buffer(0)]], texture2d<float> levels [[texture(0)]]) {
    constexpr sampler s(coord::normalized, address::repeat, filter::linear);
    float2 count = float2(levels.get_width(), levels.get_height());
    // The loudest cell under the pixel, so that thin lines are never skipped.
    float2 step = max(float2(fwidth(in.cell.x), fwidth(in.cell.y)), 1e-3);
    int2 n = int2(clamp(ceil(step), 1, 6));
    float level = -200;
    for (int y = 0; y < n.y; y++) for (int x = 0; x < n.x; x++) {
        float2 at = in.cell + ((float2(x, y) + .5) / float2(n) - .5) * step;
        at.y = clamp(at.y, .5, count.y - .5);
        level = max(level, levels.sample(s, at / count).r);
    }
    float t = clamp((level - p.floor) / (p.top - p.floor), 0., 1.);
    float3 color = hue(in.cell.y / count.y) * pow(t, 1.4);
    color = mix(color, float3(1), smoothstep(.72, 1., t) * .85);
    return float4(color, 1);
}
"""

private typealias Color4 = SIMD4<Float>

/// Premultiplied. An alpha of 0 adds light.
private func gray(_ white: Float, _ alpha: Float = 1) -> Color4 { [white * alpha, white * alpha, white * alpha, alpha] }

private func hue(_ t: Float) -> SIMD3<Float> {
    let bass = SIMD3<Float>(1, 0.22, 0.2), middle = SIMD3<Float>(0.2, 0.85, 0.4), treble = SIMD3<Float>(0.25, 0.5, 1)
    return t < 0.55 ? simd_mix(bass, middle, .init(repeating: simd_smoothstep(0.2, 0.55, t)))
        : simd_mix(middle, treble, .init(repeating: simd_smoothstep(0.55, 0.88, t)))
}

private func color(_ rgb: SIMD3<Float>, _ alpha: Float = 1) -> Color4 { Color4(rgb * alpha, alpha) }

private let bandColors: [SIMD3<Float>] = [hue(0), hue(0.55), hue(1)]

/// Draws all meters into one layer, on a thread of its own. What it shows is what
/// the speakers play at the moment the frame appears.
final class MeterRenderer: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    struct Request {
        var options = MeterOptions()
        var scale: CGFloat = 2
        var hover: CGPoint?
        var visible = false
    }

    private struct Picture {
        var frame: SIMD4<Float>
        var cells: SIMD4<Float>
        var size: SIMD2<Float>
        var floor: Float
        var top: Float
    }

    private struct Panel {
        let module: MeterModule
        let x, y, width, height: Float
        func contains(_ p: CGPoint) -> Bool {
            Float(p.x) >= x && Float(p.x) < x + width && Float(p.y) >= y && Float(p.y) < y + height
        }
    }

    let layer = CAMetalLayer()
    private let source: () -> Playhead
    private let device: MTLDevice
    private let commands: MTLCommandQueue
    private let shapes: MTLRenderPipelineState
    private let pictures: MTLRenderPipelineState
    private let levels: MTLTexture
    private let request = OSAllocatedUnfairLock(uncheckedState: Request())
    private let inFlight = DispatchSemaphore(value: 3)

    private let finished = DispatchSemaphore(value: 0)
    private var loop: CFRunLoop?
    private var link: CAMetalDisplayLink?

    // Used by the drawing thread only.
    private var canvas: MeterCanvas?
    private var buffers: [MTLBuffer?] = [nil, nil, nil]
    private var frame = 0
    private var multisample: MTLTexture?
    private var lastTime = 0.0
    /// Keeps drawing for a moment after the last change, until everything settled.
    private var activeUntil = 0.0
    private var metersShown: ObjectIdentifier?
    private var uploaded: Int64 = .min
    private var uploadedClassic = false
    private var picture: Picture?
    private var curve: [Float] = []
    private var held: [Float] = []
    private var samples: [Float] = []

    init?(source: @escaping () -> Playhead) {
        guard let device = MTLCreateSystemDefaultDevice(), let commands = device.makeCommandQueue() else { return nil }
        self.source = source
        self.device = device
        self.commands = commands
        let texture = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: 2048, height: Int(TP_SPECTROGRAM_ROWS), mipmapped: false)
        guard let library = try? device.makeLibrary(source: shaders, options: nil),
              let shapes = Self.pipeline(device, library, "shape"), let pictures = Self.pipeline(device, library, "picture"),
              let levels = device.makeTexture(descriptor: texture) else { return nil }
        self.shapes = shapes
        self.pictures = pictures
        self.levels = levels
        super.init()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.contentsGravity = .topLeft
        layer.backgroundColor = .black
    }

    private static func pipeline(_ device: MTLDevice, _ library: MTLLibrary, _ name: String) -> MTLRenderPipelineState? {
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "\(name)_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "\(name)_fragment")
        descriptor.rasterSampleCount = 4
        let target = descriptor.colorAttachments[0]!
        target.pixelFormat = .bgra8Unorm
        target.isBlendingEnabled = true
        target.sourceRGBBlendFactor = .one
        target.sourceAlphaBlendFactor = .one
        target.destinationRGBBlendFactor = .oneMinusSourceAlpha
        target.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return try? device.makeRenderPipelineState(descriptor: descriptor)
    }

    // MARK: Control, from the main thread

    func start() {
        guard loop == nil else { return }
        let ready = DispatchSemaphore(value: 0)
        let finished = finished
        let thread = Thread { [self] in
            let link = CAMetalDisplayLink(metalLayer: layer)
            link.delegate = self
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
            link.isPaused = true
            link.add(to: .current, forMode: .common)
            self.link = link
            loop = CFRunLoopGetCurrent()
            ready.signal()
            CFRunLoopRun()
            finished.signal()
        }
        thread.name = "com.temperplayer.meters"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        wake()
    }

    /// The link keeps its delegate alive, so this has to be called to let go.
    /// Returns when the thread is done, so that a later start cannot overlap it.
    func stop() {
        guard let loop else { return }
        self.loop = nil
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { [self] in
            link?.invalidate()
            link = nil
            CFRunLoopStop(loop)
        }
        CFRunLoopWakeUp(loop)
        finished.wait()
    }

    func update(_ change: (inout Request) -> Void) {
        request.withLockUnchecked { change(&$0) }
        wake()
    }

    /// Resumes drawing after something changed.
    func wake() {
        guard let loop else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { [self] in
            activeUntil = CACurrentMediaTime() + 1.5
            link?.isPaused = !request.withLockUnchecked { $0.visible }
        }
        CFRunLoopWakeUp(loop)
    }

    // MARK: Drawing

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let request = request.withLockUnchecked { $0 }
        let head = source()
        if head.isPlaying { activeUntil = update.targetPresentationTimestamp + 1.5 }
        guard request.visible, update.targetPresentationTimestamp < activeUntil else {
            link.isPaused = true
            lastTime = 0
            return
        }
        autoreleasepool { draw(into: update.drawable, at: update.targetPresentationTimestamp, request, head) }
    }

    private func draw(into drawable: CAMetalDrawable, at time: Double, _ request: Request, _ head: Playhead) {
        let target = drawable.texture
        let size = SIMD2(Float(target.width), Float(target.height)) / Float(request.scale)
        if canvas?.glyphs.scale != Float(request.scale) {
            canvas = GlyphAtlas(device: device, scale: request.scale).map(MeterCanvas.init)
        }
        guard canvas != nil, let command = commands.makeCommandBuffer() else { return }
        let elapsed = lastTime > 0 ? Float(min(0.1, time - lastTime)) : 0
        lastTime = time

        canvas!.clear()
        picture = nil
        let position = head.position(at: time)
        head.meters.use { meters in
            let stream = head.stream.pointer
            let sample = Int64(position.rounded())
            tp_meters_advance(meters, stream, sample, head.segment(at: position)?.program ?? 0)
            for panel in layout(request.options.modules, size) {
                let hover = request.hover.flatMap { panel.contains($0) ? SIMD2(Float($0.x), Float($0.y)) : nil }
                switch panel.module {
                case .spectrum: spectrum(panel, meters, stream, sample, request.options, elapsed, hover)
                case .spectrogram: spectrogram(panel, head, meters, position, request.options, size, hover)
                case .waveform: waveform(panel, meters, position, request.options)
                case .stereo: stereo(panel, meters, elapsed)
                case .scope: scope(panel, meters, stream, sample)
                case .loudness: loudness(panel, meters, elapsed)
                }
            }
        }

        inFlight.wait()
        command.addCompletedHandler { [inFlight] _ in inFlight.signal() }
        frame = (frame + 1) % buffers.count
        let count = canvas!.vertices.count
        let bytes = max(1, count) * MemoryLayout<MeterVertex>.stride
        if (buffers[frame]?.length ?? 0) < bytes { buffers[frame] = device.makeBuffer(length: bytes * 3 / 2, options: .storageModeShared) }
        if multisample?.width != target.width || multisample?.height != target.height {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: target.width, height: target.height, mipmapped: false)
            descriptor.textureType = .type2DMultisample
            descriptor.sampleCount = 4
            descriptor.usage = .renderTarget
            descriptor.storageMode = device.supportsFamily(.apple1) ? .memoryless : .private
            multisample = device.makeTexture(descriptor: descriptor)
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = multisample
        pass.colorAttachments[0].resolveTexture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .multisampleResolve
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        guard let buffer = buffers[frame], let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            command.commit()
            return
        }
        if var picture {
            encoder.setRenderPipelineState(pictures)
            encoder.setVertexBytes(&picture, length: MemoryLayout<Picture>.stride, index: 0)
            encoder.setFragmentBytes(&picture, length: MemoryLayout<Picture>.stride, index: 0)
            encoder.setFragmentTexture(levels, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        if count > 0 {
            canvas!.vertices.withUnsafeBytes { buffer.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            var points = size
            encoder.setRenderPipelineState(shapes)
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            encoder.setVertexBytes(&points, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
            encoder.setFragmentTexture(canvas!.glyphs.texture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count)
        }
        encoder.endEncoding()
        command.present(drawable)
        command.commit()
    }

    /// Two rows when there is room, otherwise one that drops what does not fit.
    private func layout(_ modules: [MeterModule], _ size: SIMD2<Float>) -> [Panel] {
        let tall = size.y >= 280 && modules.count > 2
        let upper: Set<MeterModule> = [.spectrum, .stereo, .loudness]
        let rows = tall ? [modules.filter(upper.contains), modules.filter { !upper.contains($0) }].filter { !$0.isEmpty } : [modules]
        let height = size.y / Float(max(1, rows.count))
        return rows.enumerated().flatMap { index, row -> [Panel] in
            func least(_ module: MeterModule) -> Float {
                switch module {
                case .stereo: return min(height * 0.9, 300)
                case .loudness: return 216
                case .scope: return 150
                default: return 200
                }
            }
            var row = row
            for module in [MeterModule.scope, .waveform, .stereo, .spectrogram, .loudness] where row.map(least).reduce(0, +) > size.x && row.count > 1 {
                row.removeAll { $0 == module }
            }
            let flexible = row.filter { $0 != .stereo && $0 != .loudness }
            let spare = max(0, size.x - row.map(least).reduce(0, +))
            let shares = flexible.map { $0 == .scope ? Float(0.5) : 1 }.reduce(0, +)
            var x: Float = 0
            return row.map { module in
                let share: Float = flexible.isEmpty ? 1 / Float(row.count) : module == .stereo || module == .loudness ? 0 : (module == .scope ? 0.5 : 1) / shares
                let width = least(module) + spare * share
                defer { x += width }
                if x > 0 { canvas!.fill(x, Float(index) * height, 1, height, gray(0.16)) }
                if index > 0 { canvas!.fill(x, Float(index) * height, width, 1, gray(0.16)) }
                return Panel(module: module, x: x + 1, y: Float(index) * height + 1, width: width - 1, height: height - 1)
            }
        }
    }

    private func title(_ panel: Panel, _ detail: String = "") {
        canvas!.text(panel.module.title.uppercased(), panel.x + 8, panel.y + 5, .small, gray(0.6))
        let room = panel.width - 24 - canvas!.width(panel.module.title)
        if canvas!.width(detail) < room { canvas!.text(detail, panel.x + panel.width - 8, panel.y + 5, .small, gray(0.85), .right) }
    }

    private static let octaves = log2(Float(1000))
    private func pitchPlace(_ hz: Float) -> Float { log2(hz / 20) / Self.octaves }

    private func spectrum(_ panel: Panel, _ meters: OpaquePointer, _ stream: OpaquePointer, _ sample: Int64,
                          _ options: MeterOptions, _ elapsed: Float, _ hover: SIMD2<Float>?) {
        let count = min(2048, Int(panel.width))
        guard count > 8 else { return }
        let resized = curve.count != count
        if resized { curve = .init(repeating: -200, count: count); held = curve }
        var settings = tp_spectrum_options(window: options.window, tilt: options.tilt, fall: options.fall)
        var tone = tp_tone()
        let ready = tp_meters_spectrum(meters, stream, sample, &settings, resized ? -1 : elapsed, &curve, &held, Int32(count), &tone)

        let top = panel.y + 22, bottom = panel.y + panel.height - 15
        let highest: Float = 0, lowest: Float = -96
        func y(_ db: Float) -> Float { top + (bottom - top) * min(1, max(0, (highest - db) / (highest - lowest))) }
        for db in stride(from: Float(-12), through: -84, by: -12) where panel.height > 180 || Int(db) % 24 == 0 {
            canvas!.fill(panel.x, y(db), panel.width, 0.5, gray(0.13))
            canvas!.text("\(Int(db))", panel.x + panel.width - 4, y(db) - 12, .small, gray(0.42), .right)
        }
        for (hz, name) in [(50, "50"), (100, "100"), (200, "200"), (500, "500"), (1000, "1k"), (2000, "2k"), (5000, "5k"), (10000, "10k")] as [(Float, String)] {
            let x = panel.x + pitchPlace(hz) * panel.width
            canvas!.fill(x, top, 0.5, bottom - top, gray(0.13))
            if panel.width > 380 || [100, 1000, 10000].contains(hz) { canvas!.text(name, x, bottom + 1, .small, gray(0.5), .center) }
        }
        if ready {
            let step = panel.width / Float(count)
            for i in 1..<count {
                let x0 = panel.x + (Float(i) - 0.5) * step, x1 = x0 + step
                let tint = hue((Float(i) - 0.5) / Float(count))
                let a = y(curve[i - 1]), b = y(curve[i])
                let base = color(tint, 0.10)
                canvas!.quad([x0, a], [x0, bottom], [x1, b], [x1, bottom], base * 2.4, base * 2.4)
                canvas!.line([x0, y(held[i - 1])], [x1, y(held[i])], 0.75, color(tint, 0.45))
                canvas!.line([x0, a], [x1, b], 1.5, color(simd_mix(tint, [1, 1, 1], [0.25, 0.25, 0.25])))
            }
        }
        var detail = ""
        if let hover, ready {
            let place = (hover.x - panel.x) / panel.width
            let hz = 20 * Double(exp2(place * Self.octaves))
            let level = curve[min(count - 1, max(0, Int(place * Float(count))))]
            canvas!.fill(hover.x, top, 1, bottom - top, gray(0.5))
            detail = "\(frequencyText(hz))  \(noteName(hz))  \(decibels(level)) dB"
        } else if ready, tone.db > -80 {
            detail = "\(frequencyText(Double(tone.hz)))  \(noteName(Double(tone.hz)))  \(decibels(tone.db)) dB"
        }
        title(panel, detail)
    }

    private func spectrogram(_ panel: Panel, _ head: Playhead, _ meters: OpaquePointer, _ position: Double,
                             _ options: MeterOptions, _ size: SIMD2<Float>, _ hover: SIMD2<Float>?) {
        let newest = tp_meters_spectrogram(meters, head.stream.pointer, Int64(position.rounded()), options.classicSpectrogram)
        let identity = ObjectIdentifier(head.meters)
        let capacity = Int64(levels.width)
        if metersShown != identity || uploadedClassic != options.classicSpectrogram || newest < uploaded {
            uploaded = newest - capacity
            metersShown = identity
            uploadedClassic = options.classicSpectrogram
        }
        var first = max(uploaded + 1, newest - capacity + 1)
        withUnsafeTemporaryAllocation(of: UInt16.self, capacity: levels.height) { column in
            while first <= newest {
                tp_meters_spectrogram_column(meters, first, column.baseAddress!)
                let slot = Int(((first % capacity) + capacity) % capacity)
                levels.replace(region: MTLRegionMake2D(slot, 0, 1, levels.height), mipmapLevel: 0, withBytes: column.baseAddress!, bytesPerRow: 2)
                first += 1
            }
        }
        uploaded = newest

        let columnSeconds = Double(tp_meters_column_len(meters)) / head.stream.sampleRate
        let across = options.span / columnSeconds
        let now = position / Double(tp_meters_column_len(meters))
        // Complete columns only. The gap at the edge is less than a pixel or two.
        let edge = min(now, Double(newest) + 1)
        let left = now - across
        let from = left - (left / Double(capacity)).rounded(.down) * Double(capacity)
        let width = panel.width * Float((edge - left) / across)
        picture = Picture(frame: [panel.x, panel.y, max(0, width), panel.height],
                          cells: [Float(from), Float(levels.height), Float(from + edge - left), 0],
                          size: size, floor: options.floor, top: -12)
        for (hz, name) in [(100, "100"), (1000, "1k"), (10000, "10k")] as [(Float, String)] {
            let y = panel.y + panel.height * (1 - pitchPlace(hz))
            let right = panel.x + panel.width
            canvas!.fill(right - 5, y, 5, 1, gray(0.7))
            // Below the heading.
            canvas!.text(name, right - 8, max(panel.y + 18, y - 7), .small, gray(0.8), .right)
        }
        var detail = ""
        if let hover {
            let hz = 20 * Double(exp2((1 - (hover.y - panel.y) / panel.height) * Self.octaves))
            canvas!.fill(panel.x, hover.y, panel.width, 0.5, gray(0.7))
            detail = "\(frequencyText(hz))  \(noteName(hz))"
        }
        title(panel, detail)
    }

    private func waveform(_ panel: Panel, _ meters: OpaquePointer, _ position: Double, _ options: MeterOptions) {
        let length = Double(tp_meters_column_len(meters))
        // Columns are 5 ms, the same as in the spectrogram above or beside it.
        let across = options.span * 200
        let now = position / length
        let newest = tp_meters_newest_column(meters)
        let step = panel.width / Float(across)
        let middle = panel.y + panel.height / 2 + 6, reach = panel.height / 2 - 16
        canvas!.fill(panel.x, middle, panel.width, 0.5, gray(0.2))
        var column = tp_column()
        var index = max(Int64((now - across).rounded(.down)), newest - 2047)
        while index <= newest {
            defer { index += 1 }
            tp_meters_column(meters, index, &column)
            let x = panel.x + panel.width - Float(now - Double(index)) * step
            guard x + step > panel.x, x < panel.x + panel.width, column.highest > column.lowest else { continue }
            let band = SIMD3(column.band.0, column.band.1 * 1.6, column.band.2 * 3)
            let strongest = max(band.max(), 1e-9)
            let share = band / strongest
            let mixed = bandColors[0] * share.x + bandColors[1] * share.y + bandColors[2] * share.z
            let tint = mixed / max(1, mixed.max())
            let x0 = max(panel.x, x), x1 = min(panel.x + panel.width, x + step + 0.25)
            let high = middle - min(1, column.highest) * reach, low = middle - max(-1, column.lowest) * reach
            canvas!.fill(x0, high, x1 - x0, max(0.75, low - high), color(tint, 0.95))
        }
        title(panel, String(format: "%.0f s", options.span))
    }

    private func stereo(_ panel: Panel, _ meters: OpaquePointer, _ elapsed: Float) {
        let count = 1024
        if samples.count < count * 2 * Int(TP_BANDS) { samples = .init(repeating: 0, count: count * 2 * Int(TP_BANDS)) }
        tp_meters_stereo(meters, &samples, Int32(count))
        let strip: Float = panel.height > 150 ? 44 : 14
        let side = min(panel.width / 2 - 8, (panel.height - strip - 22) / 2)
        let center = SIMD2(panel.x + panel.width / 2, panel.y + 20 + side)
        // The diamond is full scale: left only and right only run along its sides.
        let corners: [SIMD2<Float>] = [[0, -side], [side, 0], [0, side], [-side, 0]]
        for i in 0..<4 { canvas!.line(center + corners[i], center + corners[(i + 1) % 4], 0.75, gray(0.25)) }
        canvas!.line(center + corners[0], center + corners[2], 0.5, gray(0.17))
        canvas!.line(center + corners[1], center + corners[3], 0.5, gray(0.17))
        canvas!.text("L", center.x - side * 0.62 - 10, center.y - side * 0.62 - 8, .small, gray(0.55))
        canvas!.text("R", center.x + side * 0.62 + 4, center.y - side * 0.62 - 8, .small, gray(0.55))
        for band in 0..<Int(TP_BANDS) {
            var light = color(bandColors[band], 0.55)
            light.w = 0
            for i in 0..<count {
                let at = (band * count + i) * 2
                let l = samples[at], r = samples[at + 1]
                let p = center + SIMD2(r - l, -(l + r)) * (side / 2)
                let dim = light * (0.25 + 0.75 * Float(i) / Float(count))
                canvas!.fill(min(max(p.x, panel.x), panel.x + panel.width - 1), p.y, 1, 1, dim)
            }
        }

        var levels = tp_levels()
        // The loudness panel moves the levels along when it is shown.
        tp_meters_levels(meters, 0, &levels)
        let values = [levels.correlation.3, levels.correlation.0, levels.correlation.1, levels.correlation.2]
        let tints = [SIMD3<Float>(0.85, 0.85, 0.85)] + bandColors
        let shown = strip > 20 ? 4 : 1
        let x = panel.x + 20, width = panel.width - 40
        for i in 0..<shown {
            let y = panel.y + panel.height - strip + Float(i) * 8 + 4
            canvas!.fill(x, y, width, 4, gray(0.12))
            let value = min(1, max(-1, values[i]))
            canvas!.fill(x + width / 2 * (1 + min(0, value)), y, width / 2 * abs(value), 4, value < 0 ? [0.95, 0.25, 0.25, 1] : color(tints[i], 0.8))
        }
        canvas!.fill(x + width / 2, panel.y + panel.height - strip + 2, 1, Float(shown) * 8, gray(0.6))
        canvas!.text("-1", x - 16, panel.y + panel.height - strip, .small, gray(0.5))
        canvas!.text("+1", x + width + 3, panel.y + panel.height - strip, .small, gray(0.5))
        title(panel, String(format: "%+.2f", values[0]))
    }

    private func scope(_ panel: Panel, _ meters: OpaquePointer, _ stream: OpaquePointer, _ sample: Int64) {
        let count = max(16, min(1024, Int(panel.width * 1.5)))
        if samples.count < count { samples = .init(repeating: 0, count: count) }
        var hz = 0.0
        let seconds = tp_meters_scope(meters, stream, sample, &samples, Int32(count), &hz)
        let middle = panel.y + panel.height / 2 + 6, reach = panel.height / 2 - 16
        canvas!.fill(panel.x, middle, panel.width, 0.5, gray(0.25))
        for part in [Float(-1), -0.5, 0.5, 1] { canvas!.fill(panel.x, middle + part * reach, panel.width, 0.5, gray(0.12)) }
        let step = panel.width / Float(count - 1)
        for i in 1..<count {
            let a = middle - max(-1, min(1, samples[i - 1])) * reach, b = middle - max(-1, min(1, samples[i])) * reach
            canvas!.line([panel.x + Float(i - 1) * step, a], [panel.x + Float(i) * step, b], 1.5, [0.5, 0.95, 0.62, 1])
        }
        title(panel, hz > 0 ? "\(frequencyText(hz))" : String(format: "%.0f ms", seconds * 1000))
    }

    private func loudness(_ panel: Panel, _ meters: OpaquePointer, _ elapsed: Float) {
        var levels = tp_levels()
        tp_meters_levels(meters, elapsed, &levels)
        title(panel, "LUFS")
        let peak = max(levels.true_peak.0, levels.true_peak.1)
        let hot: Color4 = [1, 0.35, 0.3, 1]
        let left = panel.x + 8
        let bars = panel.x + panel.width - 84
        canvas!.text(decibels(levels.short_term), bars - 14, panel.y + 20, .large, gray(1), .right)
        let rows: [(String, String, Color4)] = [
            ("Short", "", gray(0.6)),
            ("Moment", decibels(levels.momentary), gray(0.9)),
            ("Integr", decibels(levels.integrated), gray(0.9)),
            ("Range", String(format: "%.1f", levels.range), gray(0.9)),
            ("TruePk", decibels(peak), peak > 0 ? hot : gray(0.9)),
        ]
        let line = min(18, (panel.height - 52) / 4)
        for (index, row) in rows.enumerated() {
            let y = index == 0 ? panel.y + 28 : panel.y + 50 + Float(index - 1) * line
            guard y + 12 < panel.y + panel.height else { break }
            canvas!.text(row.0, left, y, .small, gray(0.6))
            canvas!.text(row.1, bars - 14, y, .regular, row.2, .right)
        }

        let top = panel.y + 24, bottom = panel.y + panel.height - 16
        func y(_ db: Float) -> Float { top + (bottom - top) * min(1, max(0, -db / 60)) }
        for db in [Float(0), -12, -24, -36, -48] where bottom - top > 90 || Int(db) % 24 == 0 {
            canvas!.fill(bars - 5, y(db), 55, 0.5, gray(0.3))
            canvas!.text("\(Int(-db))", panel.x + panel.width - 6, y(db) - 7, .small, gray(0.5), .right)
        }
        func bar(_ x: Float, _ level: Float, _ tip: Float, _ name: String) {
            canvas!.fill(x, top, 13, bottom - top, gray(0.09))
            let from = y(level)
            canvas!.fill(x, from, 13, bottom - from, level > -9 ? [0.95, 0.75, 0.3, 1] : [0.4, 0.78, 0.5, 1])
            if tip > -60 { canvas!.fill(x, y(tip) - 1, 13, 2, tip >= -0.1 ? hot : gray(0.95)) }
            canvas!.text(name, x + 6.5, bottom + 2, .small, gray(0.6), .center)
        }
        bar(bars, levels.momentary, levels.max_momentary, "M")
        bar(bars + 18, levels.rms.0, levels.peak.0, "L")
        bar(bars + 34, levels.rms.1, levels.peak.1, "R")
    }

    private func decibels(_ value: Float) -> String { value > -120 ? String(format: "%.1f", value) : "-∞" }
}

import AppKit
import CoreText
import Metal
import simd

struct MeterVertex {
    var position: SIMD2<Float>
    /// Place in the glyph atlas. Negative for plain shapes.
    var glyph: SIMD2<Float>
    var color: SIMD4<Float>
}

/// Collects one frame of triangles. Positions are in points from the top left.
struct MeterCanvas {
    enum Style: Int, CaseIterable { case small, regular, large }

    private(set) var vertices: [MeterVertex] = []
    let glyphs: GlyphAtlas

    init(glyphs: GlyphAtlas) {
        self.glyphs = glyphs
        vertices.reserveCapacity(1 << 16)
    }

    mutating func clear() { vertices.removeAll(keepingCapacity: true) }

    mutating func quad(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>, _ d: SIMD2<Float>,
                       _ first: SIMD4<Float>, _ second: SIMD4<Float>) {
        let none = SIMD2<Float>(-1, -1)
        let p = MeterVertex(position: a, glyph: none, color: first), q = MeterVertex(position: b, glyph: none, color: first)
        let r = MeterVertex(position: c, glyph: none, color: second), s = MeterVertex(position: d, glyph: none, color: second)
        vertices.append(p); vertices.append(q); vertices.append(r)
        vertices.append(r); vertices.append(q); vertices.append(s)
    }

    mutating func fill(_ x: Float, _ y: Float, _ width: Float, _ height: Float, _ color: SIMD4<Float>) {
        quad([x, y], [x, y + height], [x + width, y], [x + width, y + height], color, color)
    }

    mutating func line(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ width: Float, _ color: SIMD4<Float>, _ end: SIMD4<Float>? = nil) {
        let along = b - a
        let length = simd_length(along)
        guard length > 0 else { return }
        let side = SIMD2(-along.y, along.x) / length * width / 2
        quad(a - side, a + side, b - side, b + side, color, end ?? color)
    }

    enum Alignment { case left, center, right }

    mutating func text(_ string: String, _ x: Float, _ y: Float, _ style: Style = .small, _ color: SIMD4<Float>, _ alignment: Alignment = .left) {
        let cell = glyphs.advance[style.rawValue]
        let height = glyphs.height[style.rawValue]
        let width = Float(string.count) * cell
        var left = alignment == .left ? x : alignment == .center ? x - width / 2 : x - width
        // On whole pixels, so letters stay sharp.
        left = (left * glyphs.scale).rounded() / glyphs.scale
        let top = (y * glyphs.scale).rounded() / glyphs.scale
        for character in string {
            if character != " ", let (from, to) = glyphs.place(character, style) {
                let box = glyphs.box(style)
                let a = MeterVertex(position: [left, top], glyph: from, color: color)
                let b = MeterVertex(position: [left, top + height], glyph: [from.x, to.y], color: color)
                let c = MeterVertex(position: [left + box, top], glyph: [to.x, from.y], color: color)
                let d = MeterVertex(position: [left + box, top + height], glyph: to, color: color)
                vertices.append(a); vertices.append(b); vertices.append(c)
                vertices.append(c); vertices.append(b); vertices.append(d)
            }
            left += cell
        }
    }

    func width(_ string: String, _ style: Style = .small) -> Float { Float(string.count) * glyphs.advance[style.rawValue] }
}

/// Letters of the monospaced system font, drawn once per display scale.
final class GlyphAtlas {
    let texture: MTLTexture
    let scale: Float
    /// By style, in points.
    private(set) var advance: [Float] = []
    private(set) var height: [Float] = []

    private static let characters = Array((32...126).map { Character(UnicodeScalar($0)!) } + ["∞", "·"])
    private static let index = Dictionary(uniqueKeysWithValues: characters.enumerated().map { ($1, $0) })
    private static let fonts: [(CGFloat, NSFont.Weight)] = [(10, .regular), (12, .medium), (22, .medium)]
    private var tops: [Int] = []
    private var cells: [(Int, Int)] = []

    init?(device: MTLDevice, scale: CGFloat) {
        self.scale = Float(scale)
        var total = 0
        var fonts: [CTFont] = []
        for (size, weight) in Self.fonts {
            let font = NSFont.monospacedSystemFont(ofSize: size, weight: weight)
            let width = ("0" as NSString).size(withAttributes: [.font: font]).width
            let line = font.ascender - font.descender
            advance.append(Float(width))
            // A pixel around each letter keeps neighbors out.
            let cell = (Int((width * scale).rounded(.up)) + 2, Int((line * scale).rounded(.up)) + 2)
            height.append(Float(cell.1) / Float(scale))
            cells.append(cell)
            tops.append(total)
            total += cell.1
            fonts.append(font as CTFont)
        }
        let width = Self.characters.count * cells.map(\.0).max()!
        guard let context = CGContext(data: nil, width: width, height: total, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        for style in fonts.indices {
            let line = NSFont.monospacedSystemFont(ofSize: Self.fonts[style].0, weight: Self.fonts[style].1)
            for (index, character) in Self.characters.enumerated() {
                let text = NSAttributedString(string: String(character), attributes: [.font: line, .foregroundColor: NSColor.white])
                context.saveGState()
                context.translateBy(x: CGFloat(index * cells[style].0 + 1), y: CGFloat(total - tops[style] - cells[style].1 + 1))
                context.scaleBy(x: scale, y: scale)
                context.textPosition = CGPoint(x: 0, y: -line.descender)
                CTLineDraw(CTLineCreateWithAttributedString(text), context)
                context.restoreGState()
            }
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: width, height: total, mipmapped: false)
        guard let texture = device.makeTexture(descriptor: descriptor), let data = context.data else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, width, total), mipmapLevel: 0, withBytes: data, bytesPerRow: width)
        self.texture = texture
    }

    func box(_ style: MeterCanvas.Style) -> Float { Float(cells[style.rawValue].0) / scale }

    func place(_ character: Character, _ style: MeterCanvas.Style) -> (SIMD2<Float>, SIMD2<Float>)? {
        guard let index = Self.index[character] else { return nil }
        let cell = cells[style.rawValue]
        let from = SIMD2(Float(index * cell.0), Float(tops[style.rawValue]))
        return (from, from + SIMD2(Float(cell.0), Float(cell.1)))
    }
}

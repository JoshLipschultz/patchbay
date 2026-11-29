// Patchbay app icon: a patch bay, a strip of jacks with patch cables hanging between them.
//
// Drawn with CoreGraphics on Apple's macOS icon grid: a 1024 canvas with an 824 x 824 body with
// continuous corners of radius 185, centred with a 100 px margin. Only the body's shadow falls in the
// margin. The body is filled edge to edge, so macOS 26 and later show it as is, not on a grey plate.
// The 16 pt and 32 pt sizes have their own simpler layouts instead of being scaled down from 1024.
//
//   swift Resources/AppIcon/make_icon.swift                 AppIcon.iconset, AppIcon.icns, AppIcon-1024.png
//   swift Resources/AppIcon/make_icon.swift --alternates    alternates/<concept>-1024.png
//   swift Resources/AppIcon/make_icon.swift --concept duo   the iconset from an alternate concept instead
//                                                            (alternates have no simplified small sizes yet)
//   --out <dir>   write there instead of next to this script
import AppKit
import ImageIO

// MARK: - Basics

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

func gradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient {
    CGGradient(colorsSpace: sRGB, colors: stops.map(\.1) as CFArray, locations: stops.map(\.0))!
}

func circle(_ c: CGPoint, _ r: CGFloat) -> CGPath {
    CGPath(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r), transform: nil)
}

func roundedRect(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

/// A rounded rectangle with continuous ("squircle") corners, the shape of a macOS app icon.
func continuousRect(_ r: CGRect, radius R: CGFloat) -> CGPath {
    let a: CGFloat = 1.52866483, b: CGFloat = 1.08849323, c: CGFloat = 0.86840694
    let d: CGFloat = 0.63149399, e: CGFloat = 0.07491100, f: CGFloat = 0.37282392, g: CGFloat = 0.16905899
    let (x0, y0, x1, y1) = (r.minX, r.minY, r.maxX, r.maxY)
    func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
    let p = CGMutablePath()
    p.move(to: P(x0 + a*R, y0))
    p.addLine(to: P(x1 - a*R, y0))
    p.addCurve(to: P(x1 - d*R, y0 + e*R), control1: P(x1 - b*R, y0), control2: P(x1 - c*R, y0))
    p.addCurve(to: P(x1 - e*R, y0 + d*R), control1: P(x1 - f*R, y0 + g*R), control2: P(x1 - g*R, y0 + f*R))
    p.addCurve(to: P(x1, y0 + a*R), control1: P(x1, y0 + c*R), control2: P(x1, y0 + b*R))
    p.addLine(to: P(x1, y1 - a*R))
    p.addCurve(to: P(x1 - e*R, y1 - d*R), control1: P(x1, y1 - b*R), control2: P(x1, y1 - c*R))
    p.addCurve(to: P(x1 - d*R, y1 - e*R), control1: P(x1 - g*R, y1 - f*R), control2: P(x1 - f*R, y1 - g*R))
    p.addCurve(to: P(x1 - a*R, y1), control1: P(x1 - c*R, y1), control2: P(x1 - b*R, y1))
    p.addLine(to: P(x0 + a*R, y1))
    p.addCurve(to: P(x0 + d*R, y1 - e*R), control1: P(x0 + b*R, y1), control2: P(x0 + c*R, y1))
    p.addCurve(to: P(x0 + e*R, y1 - d*R), control1: P(x0 + f*R, y1 - g*R), control2: P(x0 + g*R, y1 - f*R))
    p.addCurve(to: P(x0, y1 - a*R), control1: P(x0, y1 - c*R), control2: P(x0, y1 - b*R))
    p.addLine(to: P(x0, y0 + a*R))
    p.addCurve(to: P(x0 + e*R, y0 + d*R), control1: P(x0, y0 + b*R), control2: P(x0, y0 + c*R))
    p.addCurve(to: P(x0 + d*R, y0 + e*R), control1: P(x0 + g*R, y0 + f*R), control2: P(x0 + f*R, y0 + g*R))
    p.addCurve(to: P(x0 + a*R, y0), control1: P(x0 + c*R, y0), control2: P(x0 + b*R, y0))
    p.closeSubpath()
    return p
}

/// A small deterministic generator, so textures come out the same on every run.
struct Noise {
    var state: UInt64
    mutating func next() -> CGFloat {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return CGFloat(state >> 33) / CGFloat(1 << 31)
    }
}

/// A bitmap for one icon size, with a y-down coordinate space of 1024 units whatever its pixel size.
final class Canvas {
    let ctx: CGContext
    let points: Int          // the size being drawn, which picks the layout
    let unit: CGFloat        // device pixels per canvas unit

    init(points: Int, scale: Int) {
        let px = points * scale
        self.points = points
        ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        unit = CGFloat(px) / 1024
        ctx.translateBy(x: 0, y: CGFloat(px))
        ctx.scaleBy(x: unit, y: -unit)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
    }

    func layer(_ draw: () -> Void) {
        ctx.saveGState(); draw(); ctx.restoreGState()
    }

    /// Draws `draw` as one group that casts one shadow downwards. Shadows are in device space,
    /// which the canvas transform does not reach, so they are scaled here.
    func shadowed(y: CGFloat, blur: CGFloat, _ color: CGColor, _ draw: () -> Void) {
        layer {
            ctx.setShadow(offset: CGSize(width: 0, height: -y * unit), blur: blur * unit, color: color)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            draw()
            ctx.endTransparencyLayer()
        }
    }

    func clipped(to path: CGPath, _ draw: () -> Void) {
        layer { ctx.addPath(path); ctx.clip(); draw() }
    }

    func fill(_ path: CGPath, _ color: CGColor) {
        ctx.addPath(path); ctx.setFillColor(color); ctx.fillPath()
    }

    func fill(_ path: CGPath, _ g: CGGradient, from a: CGPoint, to b: CGPoint) {
        clipped(to: path) {
            ctx.drawLinearGradient(g, start: a, end: b, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
    }

    func fill(_ path: CGPath, _ g: CGGradient, center: CGPoint, radius: CGFloat) {
        clipped(to: path) {
            ctx.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius,
                                   options: [.drawsAfterEndLocation])
        }
    }

    func stroke(_ path: CGPath, width: CGFloat, _ color: CGColor) {
        ctx.addPath(path); ctx.setLineWidth(width); ctx.setStrokeColor(color); ctx.strokePath()
    }

    /// A gradient laid along the inside of an outline: a bevel or rim light.
    func rim(_ path: CGPath, width: CGFloat, _ g: CGGradient, from a: CGPoint, to b: CGPoint) {
        clipped(to: path) {
            ctx.addPath(path); ctx.setLineWidth(width * 2); ctx.replacePathWithStrokedPath(); ctx.clip()
            ctx.drawLinearGradient(g, start: a, end: b, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
    }

    func image() -> CGImage { ctx.makeImage()! }
}

func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

// MARK: - Shared parts

let bodyRect = CGRect(x: 100, y: 100, width: 824, height: 824)
let bodyPath = continuousRect(bodyRect, radius: 185)

/// The body: its shadow in the margin, then everything else clipped to it.
func body(_ c: Canvas, _ draw: () -> Void) {
    c.shadowed(y: 12, blur: 28, rgb(0x000000, 0.32)) {
        c.clipped(to: bodyPath, draw)
    }
}

struct CableColors {
    let shade: CGColor, base: CGColor, light: CGColor
}

let amber = CableColors(shade: rgb(0xB4540A), base: rgb(0xFF9A1F), light: rgb(0xFFD58A))
let cyan = CableColors(shade: rgb(0x0A5F8F), base: rgb(0x29B8F0), light: rgb(0xA6E9FF))
let coral = CableColors(shade: rgb(0xA3242B), base: rgb(0xFF5A4F), light: rgb(0xFFB3A6))
let mint = CableColors(shade: rgb(0x0E7A55), base: rgb(0x34D399), light: rgb(0xB5F5D8))

/// A cable hanging from `a` to `b`: it leaves both plugs downwards, bellies out a little, and sags.
func cablePath(_ a: CGPoint, _ b: CGPoint, sag: CGFloat, flare: CGFloat = 0) -> CGPath {
    let p = CGMutablePath()
    let dir: CGFloat = b.x >= a.x ? 1 : -1
    p.move(to: a)
    p.addCurve(to: b, control1: P(a.x - dir * flare, a.y + sag), control2: P(b.x + dir * flare, b.y + sag))
    return p
}

/// A round cable lit from the top left: a dark full-width stroke, then lighter, narrower strokes
/// nudged up and left, all kept inside the cable's outline.
func drawCable(_ c: Canvas, _ path: CGPath, width w: CGFloat, _ col: CableColors, detail: Bool) {
    c.stroke(path, width: w, col.shade)
    let outline = path.copy(strokingWithWidth: w, lineCap: .round, lineJoin: .round, miterLimit: 10)
    c.clipped(to: outline) {
        c.ctx.translateBy(x: -0.08 * w, y: -0.12 * w)
        c.stroke(path, width: 0.80 * w, col.base)
        guard detail else { return }
        c.ctx.translateBy(x: -0.07 * w, y: -0.10 * w)
        c.stroke(path, width: 0.34 * w, col.light.copy(alpha: 0.75)!)
        c.ctx.translateBy(x: -0.03 * w, y: -0.05 * w)
        c.stroke(path, width: 0.10 * w, rgb(0xFFFFFF, 0.55))
    }
}

/// The plug's boot seen end on, seated in a jack: a coloured cylinder with a softened edge.
func drawPlug(_ c: Canvas, at p: CGPoint, radius r: CGFloat, _ col: CableColors, detail: Bool) {
    c.shadowed(y: r * 0.16, blur: r * 0.40, rgb(0x000000, 0.55)) {
        c.fill(circle(p, r), gradient([(0, col.light), (0.42, col.base), (1, col.shade)]),
               from: P(p.x - r * 0.45, p.y - r), to: P(p.x + r * 0.45, p.y + r))
    }
    guard detail else { return }
    // The end face, a touch recessed: a darker chamfer ring around a flat disc.
    let f = r * 0.74
    c.fill(circle(p, f), gradient([(0, col.shade), (1, col.light)]), from: P(p.x, p.y - f), to: P(p.x, p.y + f))
    c.fill(circle(p, f * 0.84), gradient([(0, col.base), (1, col.base.copy(alpha: 0.9)!)]),
           from: P(p.x, p.y - f), to: P(p.x, p.y + f))
    c.fill(circle(p, f * 0.84), gradient([(0, rgb(0xFFFFFF, 0.28)), (0.6, rgb(0xFFFFFF, 0))]),
           from: P(p.x, p.y - f), to: P(p.x, p.y + f * 0.4))
    c.rim(circle(p, r), width: max(1.5, r * 0.05),
          gradient([(0, rgb(0xFFFFFF, 0.55)), (0.5, rgb(0xFFFFFF, 0)), (1, rgb(0x000000, 0.25))]),
          from: P(p.x, p.y - r), to: P(p.x, p.y + r))
}

/// An empty jack: a nickel bushing with a dark socket.
func drawJack(_ c: Canvas, at p: CGPoint, ring R: CGFloat, hole h: CGFloat, detail: Bool) {
    let nickel = gradient([(0, rgb(0xFFFFFF)), (0.5, rgb(0xC4C9D1)), (1, rgb(0x7E848E))])
    c.shadowed(y: R * 0.08, blur: R * 0.18, rgb(0x000000, 0.45)) {
        c.fill(circle(p, R), nickel, from: P(p.x, p.y - R), to: P(p.x, p.y + R))
    }
    if detail {
        // A chamfer stepping down to the socket, lit the other way.
        let inner = R * 0.74
        c.fill(circle(p, inner), gradient([(0, rgb(0x8A909A)), (1, rgb(0xF4F6F8))]),
               from: P(p.x, p.y - inner), to: P(p.x, p.y + inner))
        c.stroke(circle(p, R - 0.75), width: 1.5, rgb(0x000000, 0.18))
    }
    c.fill(circle(p, h), gradient([(0, rgb(0x020304)), (1, rgb(0x2A3038))]), from: P(p.x, p.y - h), to: P(p.x, p.y + h))
}

// MARK: - Concept: strip (the main icon)

/// A rack patch strip on a deep ink ground, two rows of jacks, amber and cyan cables hanging below.
struct StripLayout {
    var strip: CGRect
    var stripRadius: CGFloat
    var columns: [CGFloat]
    var rows: [CGFloat]
    var ring: CGFloat, hole: CGFloat, plug: CGFloat
    var cableWidth: CGFloat
    /// Cables back to front: (from column, from row, to column, to row, sag, flare, colours).
    var cables: [(Int, Int, Int, Int, CGFloat, CGFloat, CableColors)]
    var ears: Bool
    var brushed: Bool
    var detail: Bool

    static func forSize(_ points: Int) -> StripLayout {
        switch points {
        case ...16:
            // 16 pt: only the row of plugs, and both cables as thick as the pixels allow.
            return StripLayout(strip: CGRect(x: 160, y: 264, width: 704, height: 224), stripRadius: 56,
                               columns: [272, 432, 592, 752], rows: [400], ring: 56, hole: 28, plug: 56,
                               cableWidth: 84, cables: [(1, 0, 3, 0, 540, 30, cyan), (0, 0, 2, 0, 400, 30, amber)],
                               ears: false, brushed: false, detail: false)
        case ...32:
            // 32 pt: a row of sockets over the row of plugs, both cables.
            return StripLayout(strip: CGRect(x: 168, y: 264, width: 688, height: 248), stripRadius: 44,
                               columns: [288, 432, 592, 736], rows: [334, 444], ring: 38, hole: 24, plug: 56,
                               cableWidth: 64, cables: [(1, 1, 3, 1, 520, 32, cyan), (0, 1, 2, 1, 400, 32, amber)],
                               ears: false, brushed: false, detail: false)
        default:
            let full = points >= 256
            return StripLayout(strip: CGRect(x: 168, y: 256, width: 688, height: 232), stripRadius: 30,
                               columns: [315, 446, 578, 709], rows: [322, 422], ring: 40, hole: 17, plug: 34,
                               cableWidth: full ? 36 : 42,
                               cables: [(1, 1, 3, 1, 540, 34, cyan), (0, 1, 2, 1, 440, 34, amber)],
                               ears: true, brushed: full, detail: true)
        }
    }
}

func drawStripConcept(_ c: Canvas) {
    let L = StripLayout.forSize(c.points)
    body(c) {
        // Ground: deep ink, a little lighter behind the strip. Kept to a vertical gradient, which
        // compresses far better than a radial one and keeps the .icns under jj's 1 MiB snapshot limit.
        c.fill(bodyPath, gradient([(0, rgb(0x2B3447)), (0.34, rgb(0x354361)), (1, rgb(0x0E1219))]),
               from: P(512, 100), to: P(512, 924))
        c.rim(bodyPath, width: 3, gradient([(0, rgb(0xFFFFFF, 0.16)), (0.12, rgb(0xFFFFFF, 0))]),
              from: P(512, 100), to: P(512, 924))

        // The strip.
        let strip = roundedRect(L.strip, L.stripRadius)
        c.shadowed(y: 18, blur: 36, rgb(0x000000, 0.55)) {
            c.fill(strip, gradient([(0, rgb(0xF6F7F9)), (0.55, rgb(0xD9DDE2)), (1, rgb(0xAEB4BD))]),
                   from: P(512, L.strip.minY), to: P(512, L.strip.maxY))
        }
        if L.brushed {
            c.clipped(to: strip) {
                var n = Noise(state: 0x9A7C_B11D)
                for _ in 0..<150 {
                    let y = L.strip.minY + n.next() * L.strip.height
                    let x0 = L.strip.minX + n.next() * 120 - 60
                    let x1 = L.strip.maxX - n.next() * 120 + 60
                    let light = n.next() > 0.5
                    let alpha = 0.03 + n.next() * 0.05
                    c.ctx.setStrokeColor(light ? rgb(0xFFFFFF, alpha) : rgb(0x40464F, alpha))
                    c.ctx.setLineWidth(1 + n.next() * 1.5)
                    c.ctx.move(to: P(x0, y)); c.ctx.addLine(to: P(x1, y)); c.ctx.strokePath()
                }
            }
        }
        c.rim(strip, width: 3, gradient([(0, rgb(0xFFFFFF, 0.95)), (0.2, rgb(0xFFFFFF, 0)),
                                         (0.8, rgb(0x000000, 0)), (1, rgb(0x000000, 0.28))]),
              from: P(512, L.strip.minY), to: P(512, L.strip.maxY))
        if L.ears {
            for x in [L.strip.minX + 40, L.strip.maxX - 40] {
                let slot = roundedRect(CGRect(x: x - 12, y: L.strip.midY - 34, width: 24, height: 68), 12)
                c.fill(slot, gradient([(0, rgb(0x0B0D11)), (1, rgb(0x353B45))]),
                       from: P(x, L.strip.midY - 34), to: P(x, L.strip.midY + 34))
                c.rim(slot, width: 1.5, gradient([(0, rgb(0x000000, 0)), (0.7, rgb(0x000000, 0)), (1, rgb(0xFFFFFF, 0.9))]),
                      from: P(x, L.strip.midY - 34), to: P(x, L.strip.midY + 34))
            }
        }

        // Jacks, then cables (each casting onto what is behind it), then the plugs on top.
        for y in L.rows { for x in L.columns {
            drawJack(c, at: P(x, y), ring: L.ring, hole: L.hole, detail: L.detail)
        } }
        let shadowY = L.detail ? 22.0 : 14.0
        for (fc, fr, tc, tr, sag, flare, col) in L.cables {
            let a = P(L.columns[fc], L.rows[fr]), b = P(L.columns[tc], L.rows[tr])
            c.shadowed(y: shadowY, blur: L.detail ? 26 : 16, rgb(0x000000, 0.5)) {
                drawCable(c, cablePath(a, b, sag: sag, flare: flare), width: L.cableWidth, col, detail: L.detail)
            }
        }
        for (fc, fr, tc, tr, _, _, col) in L.cables {
            for p in [P(L.columns[fc], L.rows[fr]), P(L.columns[tc], L.rows[tr])] {
                drawPlug(c, at: p, radius: L.plug, col, detail: L.detail)
            }
        }
    }
}

// MARK: - Concept: faceplate (alternate)

/// The whole icon is a graphite jack panel: a 3 x 3 grid, coral and mint cables crossing it.
func drawFaceplateConcept(_ c: Canvas) {
    body(c) {
        c.fill(bodyPath, gradient([(0, rgb(0x4E535C)), (1, rgb(0x24272D))]), from: P(512, 100), to: P(512, 924))
        c.fill(bodyPath, gradient([(0, rgb(0xFFFFFF, 0.10)), (1, rgb(0xFFFFFF, 0))]), center: P(330, 200), radius: 640)
        var n = Noise(state: 0x51A7_E0F1)
        c.clipped(to: bodyPath) {
            for _ in 0..<220 {
                let x = 100 + n.next() * 824
                let alpha = 0.012 + n.next() * 0.022
                c.ctx.setStrokeColor(n.next() > 0.5 ? rgb(0xFFFFFF, alpha) : rgb(0x000000, alpha))
                c.ctx.setLineWidth(1 + n.next())
                c.ctx.move(to: P(x, 100)); c.ctx.addLine(to: P(x, 924)); c.ctx.strokePath()
            }
        }
        c.rim(bodyPath, width: 4, gradient([(0, rgb(0xFFFFFF, 0.30)), (0.1, rgb(0xFFFFFF, 0)),
                                            (0.9, rgb(0x000000, 0)), (1, rgb(0x000000, 0.35))]),
              from: P(512, 100), to: P(512, 924))
        // Screws in the corners.
        for (x, y) in [(232.0, 232.0), (792.0, 232.0), (232.0, 792.0), (792.0, 792.0)] {
            let p = P(x, y)
            c.shadowed(y: 2, blur: 4, rgb(0x000000, 0.5)) {
                c.fill(circle(p, 17), gradient([(0, rgb(0xE9ECEF)), (1, rgb(0x7C828B))]), from: P(x, y - 17), to: P(x, y + 17))
            }
            c.layer {
                c.ctx.translateBy(x: x, y: y); c.ctx.rotate(by: .pi / 5)
                c.fill(roundedRect(CGRect(x: -11, y: -2.5, width: 22, height: 5), 2.5), rgb(0x3A3F47))
            }
        }
        let grid: [CGFloat] = [300, 512, 724]
        for y in grid { for x in grid {
            drawJack(c, at: P(x, y), ring: 64, hole: 27, detail: true)
        } }
        // Each cable: from, two control points, to. Both hang across the grid, over a jack or two.
        let cables: [(CGPoint, CGPoint, CGPoint, CGPoint, CableColors)] = [
            (P(724, 300), P(650, 560), P(270, 950), P(300, 724), mint),
            (P(300, 300), P(370, 620), P(720, 800), P(724, 512), coral),
        ]
        for (a, c1, c2, b, col) in cables {
            let path = CGMutablePath()
            path.move(to: a)
            path.addCurve(to: b, control1: c1, control2: c2)
            c.shadowed(y: 26, blur: 30, rgb(0x000000, 0.55)) {
                drawCable(c, path, width: 44, col, detail: true)
            }
        }
        for (a, _, _, b, col) in cables {
            drawPlug(c, at: a, radius: 52, col, detail: true)
            drawPlug(c, at: b, radius: 52, col, detail: true)
        }
    }
}

// MARK: - Concept: duo (alternate)

/// Bold and light, seen from above: two big jacks on an aluminium face, joined by one thick cable
/// lying in an S and shading from amber to rose along its length.
func drawDuoConcept(_ c: Canvas) {
    body(c) {
        c.fill(bodyPath, gradient([(0, rgb(0xF7F8FA)), (1, rgb(0xC9CED6))]), from: P(512, 100), to: P(512, 924))
        c.fill(bodyPath, gradient([(0, rgb(0xFFFFFF, 0.6)), (1, rgb(0xFFFFFF, 0))]), center: P(400, 240), radius: 560)
        c.rim(bodyPath, width: 4, gradient([(0, rgb(0xFFFFFF, 0.9)), (0.1, rgb(0xFFFFFF, 0)),
                                            (0.9, rgb(0x000000, 0)), (1, rgb(0x000000, 0.18))]),
              from: P(512, 100), to: P(512, 924))
        let a = P(300, 700), b = P(724, 324)
        for p in [a, b] { drawJack(c, at: p, ring: 108, hole: 46, detail: true) }
        let path = CGMutablePath()
        path.move(to: a)
        path.addCurve(to: b, control1: P(a.x + 420, a.y + 30), control2: P(b.x - 420, b.y - 30))
        let w: CGFloat = 84
        let outline = path.copy(strokingWithWidth: w, lineCap: .round, lineJoin: .round, miterLimit: 10)
        let along = gradient([(0, rgb(0xFFA21A)), (1, rgb(0xFF3B6B))])
        c.shadowed(y: 22, blur: 30, rgb(0x2A1020, 0.40)) {
            c.fill(outline, along, from: a, to: b)
            c.clipped(to: outline) {
                // Darken the whole cable, then lay the colour back on nudged up and left, then the highlights.
                c.ctx.setBlendMode(.multiply)
                c.stroke(path, width: w, rgb(0x9A2040, 0.55))
                c.ctx.setBlendMode(.normal)
                c.ctx.translateBy(x: -0.08 * w, y: -0.12 * w)
                c.fill(outline, along, from: a, to: b)
                c.ctx.translateBy(x: -0.07 * w, y: -0.10 * w)
                c.stroke(path, width: 0.30 * w, rgb(0xFFFFFF, 0.38))
                c.ctx.translateBy(x: -0.03 * w, y: -0.05 * w)
                c.stroke(path, width: 0.09 * w, rgb(0xFFFFFF, 0.6))
            }
        }
        drawPlug(c, at: a, radius: 90, CableColors(shade: rgb(0xB65A00), base: rgb(0xFFA21A), light: rgb(0xFFD99A)), detail: true)
        drawPlug(c, at: b, radius: 90, CableColors(shade: rgb(0xA0123F), base: rgb(0xFF3B6B), light: rgb(0xFFB0C4)), detail: true)
    }
}

// MARK: - Output

enum Concept: String, CaseIterable {
    case strip, faceplate, duo
    func draw(_ c: Canvas) {
        switch self {
        case .strip: drawStripConcept(c)
        case .faceplate: drawFaceplateConcept(c)
        case .duo: drawDuoConcept(c)
        }
    }
}

func render(_ concept: Concept, points: Int, scale: Int) -> CGImage {
    let c = Canvas(points: points, scale: scale)
    concept.draw(c)
    return c.image()
}

func writePNG(_ image: CGImage, to url: URL) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("could not write \(url.path)") }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("make_icon: \(message)\n".utf8))
    exit(1)
}

var outDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
var concept = Concept.strip
var alternates = false
var args = Array(CommandLine.arguments.dropFirst())
while !args.isEmpty {
    switch args.removeFirst() {
    case "--out" where !args.isEmpty: outDir = URL(fileURLWithPath: args.removeFirst(), isDirectory: true)
    case "--concept" where !args.isEmpty:
        let name = args.removeFirst()
        guard let c = Concept(rawValue: name) else { fail("unknown concept \(name)") }
        concept = c
    case "--alternates": alternates = true
    case let other: fail("unknown argument \(other); see the comment at the top of this file")
    }
}

let fm = FileManager.default
if alternates {
    let dir = outDir.appendingPathComponent("alternates")
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    for alt in Concept.allCases where alt != .strip {
        let url = dir.appendingPathComponent("\(alt.rawValue)-1024.png")
        writePNG(render(alt, points: 512, scale: 2), to: url)
        print("wrote \(url.path)")
    }
} else {
    let iconset = outDir.appendingPathComponent("AppIcon.iconset")
    try? fm.removeItem(at: iconset)
    try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
    for points in [16, 32, 128, 256, 512] {
        // No 16 and 32 pt @1x: on macOS 26 and later a legacy .icns that has them is drawn on a
        // grey plate at those sizes (non-Retina displays). Without them the system scales the @2x
        // drawings, which have their own simplified layouts, and shows no plate at any size.
        for scale in points <= 32 ? [2] : [1, 2] {
            let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
            writePNG(render(concept, points: points, scale: scale), to: iconset.appendingPathComponent(name))
        }
    }
    let preview = outDir.appendingPathComponent("AppIcon-1024.png")
    writePNG(render(concept, points: 512, scale: 2), to: preview)
    let icns = outDir.appendingPathComponent("AppIcon.icns")
    let iconutil = Process()
    iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    iconutil.arguments = ["-c", "icns", iconset.path, "-o", icns.path]
    try iconutil.run()
    iconutil.waitUntilExit()
    guard iconutil.terminationStatus == 0 else { fail("iconutil failed") }
    print("wrote \(iconset.path), \(icns.path), \(preview.path)")
}

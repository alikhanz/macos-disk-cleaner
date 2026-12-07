// Draws the app icon (a sunburst on a dark squircle) and writes a 1024×1024 PNG.
// Usage: swift scripts/make-icon.swift <output.png>
import AppKit

let size: CGFloat = 1024
let output = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.png"

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

// Squircle background following the macOS icon grid (824 pt body, 100 pt margin).
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let squircle = CGPath(roundedRect: body, cornerWidth: 186, cornerHeight: 186, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: NSColor.black.withAlphaComponent(0.35).cgColor)
ctx.addPath(squircle)
ctx.setFillColor(NSColor.black.cgColor)
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(squircle)
ctx.clip()
let gradient = CGGradient(colorsSpace: space, colors: [
    NSColor(calibratedRed: 0.10, green: 0.12, blue: 0.24, alpha: 1).cgColor,
    NSColor(calibratedRed: 0.20, green: 0.14, blue: 0.38, alpha: 1).cgColor,
] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 924), end: CGPoint(x: 0, y: 100), options: [])

// Sunburst rings: (start, end) in fractions of a turn, ring index, hue.
let center = CGPoint(x: 512, y: 512)
let inner: CGFloat = 112, ringWidth: CGFloat = 92, gap: CGFloat = 8
let arcs: [(Double, Double, Int, Double)] = [
    (0.00, 0.42, 0, 0.58), (0.42, 0.68, 0, 0.08), (0.68, 0.86, 0, 0.36), (0.86, 0.96, 0, 0.95), (0.96, 1.00, 0, 0.74),
    (0.00, 0.25, 1, 0.58), (0.25, 0.36, 1, 0.58), (0.42, 0.60, 1, 0.08), (0.68, 0.80, 1, 0.36), (0.86, 0.93, 1, 0.95),
    (0.00, 0.16, 2, 0.58), (0.42, 0.52, 2, 0.08), (0.68, 0.75, 2, 0.36),
]
for (start, end, ring, hue) in arcs {
    let r0 = inner + CGFloat(ring) * ringWidth + gap / 2
    let r1 = r0 + ringWidth - gap
    // 0 at 12 o'clock, clockwise (CoreGraphics y grows upwards here).
    let a0 = CGFloat(.pi / 2 - start * 2 * .pi) - 0.012
    let a1 = CGFloat(.pi / 2 - end * 2 * .pi) + 0.012
    let path = CGMutablePath()
    path.addArc(center: center, radius: r1, startAngle: a0, endAngle: a1, clockwise: true)
    path.addArc(center: center, radius: r0, startAngle: a1, endAngle: a0, clockwise: false)
    path.closeSubpath()
    let saturation = 0.72 - Double(ring) * 0.12, brightness = 0.92 + Double(ring) * 0.03
    ctx.addPath(path)
    ctx.setFillColor(NSColor(calibratedHue: hue, saturation: saturation, brightness: brightness, alpha: 1).cgColor)
    ctx.fillPath()
}
// Centre disc.
ctx.setFillColor(NSColor.white.withAlphaComponent(0.92).cgColor)
ctx.fillEllipse(in: CGRect(x: center.x - inner + 14, y: center.y - inner + 14, width: (inner - 14) * 2, height: (inner - 14) * 2))
ctx.restoreGState()

let image = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))

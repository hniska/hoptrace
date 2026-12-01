// Draws the app icon (1024 px). Usage: swift scripts/make-icon.swift out.png
import AppKit

let size: CGFloat = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext
let inset: CGFloat = 100
let rect = CGRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
let bg = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)
NSGradient(colors: [NSColor(red: 0.05, green: 0.12, blue: 0.25, alpha: 1), NSColor(red: 0.06, green: 0.32, blue: 0.45, alpha: 1)])!
    .draw(in: bg, angle: 90)

// Hops: dots rising left to right, joined by a trace line.
let pts: [CGPoint] = [(230, 330), (360, 420), (490, 390), (620, 560), (750, 700)].map { CGPoint(x: $0.0, y: $0.1) }
ctx.setStrokeColor(NSColor(white: 1, alpha: 0.35).cgColor)
ctx.setLineWidth(10)
ctx.setLineDash(phase: 0, lengths: [26, 18])
ctx.move(to: pts[0])
for p in pts.dropFirst() { ctx.addLine(to: p) }
ctx.strokePath()
ctx.setLineDash(phase: 0, lengths: [])
let colors: [NSColor] = [.systemGreen, .systemGreen, .systemYellow, .systemGreen, .white]
for (p, c) in zip(pts, colors) {
    let r: CGFloat = p == pts.last ? 58 : 40
    ctx.setFillColor(c.cgColor)
    ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
}
// Latency band under the trace.
ctx.setFillColor(NSColor(white: 1, alpha: 0.12).cgColor)
ctx.fill(CGRect(x: 200, y: 200, width: 624, height: 50))
ctx.setFillColor(NSColor.systemRed.withAlphaComponent(0.9).cgColor)
ctx.fill(CGRect(x: 560, y: 200, width: 40, height: 50))
NSGraphicsContext.restoreGraphicsState()

try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))

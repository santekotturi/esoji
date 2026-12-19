// Draws the DMG window's background (660 x 400 points, plus @2x): "Drag esoji to Applications" and an arrow
// between where the two icons sit (scripts/dmg-settings.py places them at x 165 and 495, y 200).
// Run: swift design/dmg/make-background.swift   (writes background.png and background@2x.png next to this file)
import AppKit

let size = CGSize(width: 660, height: 400)
let here = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()

func render(scale: CGFloat) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let bounds = CGRect(origin: .zero, size: size)

    // soft light wash with a hint of esoji's purple and coral
    NSGradient(colors: [NSColor(srgbRed: 0.97, green: 0.96, blue: 1.0, alpha: 1),
                        NSColor(srgbRed: 1.0, green: 0.96, blue: 0.95, alpha: 1)])!.draw(in: bounds, angle: -20)

    let para = NSMutableParagraphStyle(); para.alignment = .center
    func text(_ s: String, y: CGFloat, size: CGFloat, weight: NSFont.Weight, alpha: CGFloat) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: weight),
                                                    .foregroundColor: NSColor(white: 0.12, alpha: alpha), .paragraphStyle: para]
        NSAttributedString(string: s, attributes: attrs).draw(in: CGRect(x: 0, y: y, width: 660, height: size * 1.5))
    }
    // AppKit's origin is bottom-left: the title near the top, the hint near the bottom
    text("Drag esoji to Applications", y: 330, size: 22, weight: .semibold, alpha: 0.9)
    text("Then open it from Applications or Spotlight.", y: 42, size: 13, weight: .regular, alpha: 0.55)

    // the arrow, between the icons (icon centres at y 200 from the top = 200 from the bottom): a gentle arc in
    // near-black, like a hand-drawn "this way", with a solid head
    let ink = NSColor(white: 0.1, alpha: 0.88)
    let start = CGPoint(x: 274, y: 196), end = CGPoint(x: 372, y: 196)
    let c1 = CGPoint(x: 300, y: 214), c2 = CGPoint(x: 346, y: 214)
    let arc = NSBezierPath()
    arc.move(to: start)
    arc.curve(to: end, controlPoint1: c1, controlPoint2: c2)
    arc.lineWidth = 3; arc.lineCapStyle = .round
    ink.setStroke(); arc.stroke()
    // the head continues the curve's direction at its end
    let dx = end.x - c2.x, dy = end.y - c2.y, n = (dx * dx + dy * dy).squareRoot()
    let ux = dx / n, uy = dy / n, len: CGFloat = 15, w: CGFloat = 7
    let tip = CGPoint(x: end.x + ux * len * 0.6, y: end.y + uy * len * 0.6)
    let base = CGPoint(x: tip.x - ux * len, y: tip.y - uy * len)
    let head = NSBezierPath()
    head.move(to: tip)
    head.line(to: CGPoint(x: base.x - uy * w, y: base.y + ux * w))
    head.line(to: CGPoint(x: base.x + uy * w, y: base.y - ux * w))
    head.close()
    ink.setFill(); head.fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

try! render(scale: 1).write(to: here.appendingPathComponent("background.png"))
try! render(scale: 2).write(to: here.appendingPathComponent("background@2x.png"))
print("wrote background.png and background@2x.png")

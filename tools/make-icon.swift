// Draws the ProjectOS app icon (two panels and an arrow) and writes AppIcon.iconset. Run: swift tools/make-icon.swift
import AppKit

func draw(_ size: Int) -> Data {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let inset = s * 0.09
    let body = NSBezierPath(roundedRect: NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset), xRadius: s * 0.2, yRadius: s * 0.2)
    NSGradient(starting: NSColor(calibratedRed: 0.16, green: 0.45, blue: 0.93, alpha: 1),
               ending: NSColor(calibratedRed: 0.05, green: 0.23, blue: 0.62, alpha: 1))!.draw(in: body, angle: -90)

    // Two file panels
    let panelWidth = s * 0.30, panelHeight = s * 0.50, top = s * 0.25
    for x in [s * 0.17, s * 0.53] {
        let panel = NSBezierPath(roundedRect: NSRect(x: x, y: top, width: panelWidth, height: panelHeight), xRadius: s * 0.035, yRadius: s * 0.035)
        NSColor.white.withAlphaComponent(0.96).setFill()
        panel.fill()
        NSColor(calibratedRed: 0.62, green: 0.72, blue: 0.9, alpha: 1).setFill()
        for row in 0..<4 {
            let y = top + panelHeight - s * 0.09 - CGFloat(row) * s * 0.105
            NSBezierPath(roundedRect: NSRect(x: x + s * 0.04, y: y, width: panelWidth - s * 0.08, height: s * 0.045),
                         xRadius: s * 0.02, yRadius: s * 0.02).fill()
        }
    }
    // The arrow from the left panel to the right one
    let arrow = NSBezierPath()
    let midY = s * 0.5, x0 = s * 0.33, x1 = s * 0.69, half = s * 0.065, head = s * 0.15
    arrow.move(to: NSPoint(x: x0, y: midY + half))
    arrow.line(to: NSPoint(x: x1 - head, y: midY + half))
    arrow.line(to: NSPoint(x: x1 - head, y: midY + head))
    arrow.line(to: NSPoint(x: x1 + s * 0.03, y: midY))
    arrow.line(to: NSPoint(x: x1 - head, y: midY - head))
    arrow.line(to: NSPoint(x: x1 - head, y: midY - half))
    arrow.line(to: NSPoint(x: x0, y: midY - half))
    arrow.close()
    NSColor(calibratedRed: 1.0, green: 0.62, blue: 0.1, alpha: 1).setFill()
    arrow.fill()
    NSColor(calibratedRed: 0.05, green: 0.23, blue: 0.62, alpha: 1).setStroke()
    arrow.lineWidth = max(1, s * 0.012)
    arrow.stroke()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let out = "AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
    try! draw(points * scale).write(to: URL(fileURLWithPath: out + "/" + name))
}
print("wrote \(out)")

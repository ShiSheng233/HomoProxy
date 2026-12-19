import AppKit
import Foundation

// Draw the original network mark at every destination size to keep small sizes sharp.
let destination = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
func rgb(_ r: Int, _ g: Int, _ b: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
}
for size in [16, 32, 128, 256, 512] {
    for scale in 1...2 {
        let side = size * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                   isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let context = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let c = context.cgContext
        c.scaleBy(x: CGFloat(side) / 1024, y: CGFloat(side) / 1024)
        let base = NSBezierPath(roundedRect: NSRect(x: 90, y: 90, width: 844, height: 844), xRadius: 202, yRadius: 202)
        c.setShadow(offset: CGSize(width: 0, height: -15), blur: 26, color: NSColor.black.withAlphaComponent(0.23).cgColor)
        rgb(119,47,35).setFill()
        base.fill()
        c.setShadow(offset: .zero, blur: 0, color: nil)
        NSGradient(colors: [rgb(255,192,85), rgb(219,90,40), rgb(104,41,59)])!.draw(in: base, angle: -73)
        NSColor.white.withAlphaComponent(0.35).setStroke()
        base.lineWidth = 5
        base.stroke()
        let link = NSBezierPath()
        link.move(to: NSPoint(x: 306, y: 285))
        link.line(to: NSPoint(x: 306, y: 700))
        link.move(to: NSPoint(x: 306, y: 434))
        link.curve(to: NSPoint(x: 718, y: 596), controlPoint1: NSPoint(x: 510, y: 434), controlPoint2: NSPoint(x: 514, y: 596))
        link.move(to: NSPoint(x: 718, y: 324))
        link.line(to: NSPoint(x: 718, y: 739))
        link.lineCapStyle = .round
        link.lineWidth = 104
        NSColor.white.setStroke()
        link.stroke()
        for (x,y) in [(306.0,700.0), (718.0,324.0)] {
            NSColor.white.setFill()
            NSBezierPath(ovalIn: NSRect(x: x-104,y:y-104,width:208,height:208)).fill()
            rgb(173,63,34).setFill()
            NSBezierPath(ovalIn: NSRect(x:x-47,y:y-47,width:94,height:94)).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        let file = destination.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        try rep.representation(using: .png, properties: [:])!.write(to: file)
    }
}

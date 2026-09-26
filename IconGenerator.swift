import AppKit

let size = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

let background = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
NSGradient(starting: NSColor(calibratedRed: 0.20, green: 0.24, blue: 0.34, alpha: 1),
           ending: NSColor(calibratedRed: 0.08, green: 0.10, blue: 0.16, alpha: 1))!.draw(in: background, angle: -90)

let photo = NSRect(x: 200, y: 250, width: 624, height: 524)
NSColor.white.setFill()
NSBezierPath(roundedRect: photo, xRadius: 40, yRadius: 40).fill()

let inner = photo.insetBy(dx: 30, dy: 30)
NSGraphicsContext.saveGraphicsState()
NSBezierPath(roundedRect: inner, xRadius: 18, yRadius: 18).addClip()
NSGradient(starting: NSColor(calibratedRed: 0.24, green: 0.56, blue: 0.98, alpha: 1),
           ending: NSColor(calibratedRed: 0.70, green: 0.87, blue: 1.0, alpha: 1))!.draw(in: inner, angle: -90)

NSColor(calibratedRed: 1.0, green: 0.82, blue: 0.25, alpha: 1).setFill()
NSBezierPath(ovalIn: NSRect(x: inner.maxX - 190, y: inner.maxY - 180, width: 110, height: 110)).fill()

func mountain(_ left: CGFloat, _ peakX: CGFloat, _ peakY: CGFloat, _ right: CGFloat, _ color: NSColor) {
    let path = NSBezierPath()
    path.move(to: NSPoint(x: left, y: inner.minY))
    path.line(to: NSPoint(x: peakX, y: inner.minY + peakY))
    path.line(to: NSPoint(x: right, y: inner.minY))
    path.close()
    color.setFill()
    path.fill()
}
mountain(inner.minX + 150, inner.minX + 380, 290, inner.maxX + 80, NSColor(calibratedRed: 0.30, green: 0.68, blue: 0.40, alpha: 1))
mountain(inner.minX - 40, inner.minX + 170, 210, inner.minX + 400, NSColor(calibratedRed: 0.16, green: 0.50, blue: 0.30, alpha: 1))
NSGraphicsContext.restoreGraphicsState()

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))

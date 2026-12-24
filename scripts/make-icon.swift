// Draws Resources/AppIcon.icns. Run from the top folder: swift scripts/make-icon.swift. The arrow is drawn by hand because Apple does not allow its symbols in app icons.
import AppKit
import SwiftUI

func icon(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let c = NSGraphicsContext(bitmapImageRep: rep)!.cgContext, k = CGFloat(pixels) / 1024
    c.scaleBy(x: k, y: k)
    func color(_ hex: Int, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: a) }
    func fill(_ p: CGPath, _ top: Int, _ bottom: Int) {
        let b = p.boundingBoxOfPath
        c.saveGState(); c.addPath(p); c.clip()
        c.drawLinearGradient(CGGradient(colorsSpace: nil, colors: [color(top), color(bottom)] as CFArray, locations: nil)!, start: CGPoint(x: b.midX, y: b.maxY), end: CGPoint(x: b.midX, y: b.minY), options: [])
        c.restoreGState()
    }
    func shadow(_ p: CGPath, _ alpha: CGFloat, _ blur: CGFloat, _ down: CGFloat) {
        c.saveGState(); c.setShadow(offset: CGSize(width: 0, height: -down * k), blur: blur * k, color: color(0x001a4d, alpha)); c.addPath(p); c.setFillColor(color(0xffffff)); c.fillPath(); c.restoreGState()
    }
    let plate = RoundedRectangle(cornerRadius: 185, style: .continuous).path(in: CGRect(x: 100, y: 100, width: 824, height: 824)).cgPath
    shadow(plate, 0.35, 24, 10); fill(plate, 0x3FA9FF, 0x0A4FE0)

    // The arrow goes back around, counterclockwise from the lower left to its head at the upper left.
    let mid = CGPoint(x: 520, y: 500), r: CGFloat = 232, w: CGFloat = 84, tip = CGFloat.pi * 0.80
    let arc = CGMutablePath(); arc.addArc(center: mid, radius: r, startAngle: -.pi * 0.80, endAngle: tip, clockwise: false)
    let arrow = CGMutablePath(); arrow.addPath(arc.copy(strokingWithWidth: w, lineCap: .round, lineJoin: .round, miterLimit: 1))
    let end = CGPoint(x: mid.x + r * cos(tip), y: mid.y + r * sin(tip)), along = CGPoint(x: -sin(tip), y: cos(tip)), out = CGPoint(x: cos(tip), y: sin(tip))
    func at(_ a: CGFloat, _ o: CGFloat) -> CGPoint { CGPoint(x: end.x + along.x * a + out.x * o, y: end.y + along.y * a + out.y * o) }
    let head = CGMutablePath(); head.addLines(between: [at(150, 14), at(-6, 112), at(-6, -84)]); head.closeSubpath()
    let shape = arrow.union(head.union(head.copy(strokingWithWidth: 34, lineCap: .round, lineJoin: .round, miterLimit: 1)))
    shadow(shape, 0.25, 20, 8); fill(shape, 0xFFFFFF, 0xE3EFFF)

    // The file that comes back.
    let page = CGMutablePath(), f = CGRect(x: 474, y: 410, width: 124, height: 164), fold: CGFloat = 46
    page.addLines(between: [CGPoint(x: f.minX, y: f.minY), CGPoint(x: f.maxX, y: f.minY), CGPoint(x: f.maxX, y: f.maxY - fold), CGPoint(x: f.maxX - fold, y: f.maxY), CGPoint(x: f.minX, y: f.maxY)]); page.closeSubpath()
    fill(page.union(page.copy(strokingWithWidth: 24, lineCap: .round, lineJoin: .round, miterLimit: 1)), 0xFFFFFF, 0xE3EFFF)
    return rep.representation(using: .png, properties: [:])!
}

let set = NSTemporaryDirectory() + "AppIcon-\(getpid()).iconset"
try FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)
for s in [16, 32, 128, 256, 512] {
    try icon(s).write(to: URL(fileURLWithPath: "\(set)/icon_\(s)x\(s).png"))
    try icon(s * 2).write(to: URL(fileURLWithPath: "\(set)/icon_\(s)x\(s)@2x.png"))
}
let p = try Process.run(URL(fileURLWithPath: "/usr/bin/iconutil"), arguments: ["-c", "icns", set, "-o", "Resources/AppIcon.icns"]); p.waitUntilExit()
try FileManager.default.removeItem(atPath: set)
exit(p.terminationStatus)

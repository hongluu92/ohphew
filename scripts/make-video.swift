// Draws the demo video: swift scripts/make-video.swift CAPTURES FRAMES
// The alert and the window are photographs of the real app (alarm.png, after.png); the folder and the chat around them are drawn.
// Then: ffmpeg -framerate 30 -i FRAMES/%04d.png ... (see scripts/make-video.sh)
import AppKit

let captures = CommandLine.arguments[1], out = CommandLine.arguments[2]
let alarm = NSImage(contentsOfFile: captures + "/alarm.png")!, window = NSImage(contentsOfFile: captures + "/after.png")!, icon = NSImage(contentsOfFile: "Resources/AppIcon.icns")!
let W: CGFloat = 1280, H: CGFloat = 720, fps = 30.0, length = 14.0

func rgb(_ h: Int, _ a: CGFloat = 1) -> NSColor { NSColor(srgbRed: CGFloat(h >> 16) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: a) }
/// 0 before `from`, 1 after `from + for`, eased in between.
func ease(_ t: Double, _ from: Double, _ d: Double = 0.4) -> CGFloat { let x = min(max((t - from) / d, 0), 1); return CGFloat(1 - pow(1 - x, 3)) }
func box(_ r: NSRect, _ radius: CGFloat, _ c: NSColor, shadow: Bool = false) {
    NSGraphicsContext.saveGraphicsState()
    if shadow { let s = NSShadow(); s.shadowColor = rgb(0, 0.35); s.shadowBlurRadius = 30; s.shadowOffset = NSSize(width: 0, height: -12); s.set() }
    c.setFill(); NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
    NSGraphicsContext.restoreGraphicsState()
}
func text(_ s: String, _ p: NSPoint, _ size: CGFloat, _ c: NSColor, _ weight: NSFont.Weight = .regular, center: Bool = false, mono: Bool = false) {
    let a = NSAttributedString(string: s, attributes: [.font: mono ? NSFont.monospacedSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: c])
    a.draw(at: NSPoint(x: center ? p.x - a.size().width / 2 : p.x, y: p.y))
}
func image(_ i: NSImage, _ r: NSRect, _ alpha: CGFloat = 1, radius: CGFloat = 0) {
    if radius > 0 { box(r, radius, rgb(0xFFFFFF, alpha), shadow: true) }
    NSGraphicsContext.saveGraphicsState()
    if radius > 0 { NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).addClip() }
    i.draw(in: r, from: .zero, operation: .sourceOver, fraction: alpha, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
    NSGraphicsContext.restoreGraphicsState()
}
func folder(_ x: CGFloat, _ y: CGFloat, _ s: CGFloat) {
    box(NSRect(x: x - 48 * s, y: y - 38 * s, width: 42 * s, height: 24 * s), 7 * s, rgb(0x2F8FE8)); box(NSRect(x: x - 48 * s, y: y - 30 * s, width: 96 * s, height: 68 * s), 8 * s, rgb(0x2F8FE8)); box(NSRect(x: x - 48 * s, y: y - 20 * s, width: 96 * s, height: 58 * s), 8 * s, rgb(0x62B5F9))
}
func page(_ x: CGFloat, _ y: CGFloat, _ s: CGFloat) {
    box(NSRect(x: x - 31 * s, y: y - 41 * s, width: 62 * s, height: 82 * s), 5 * s, rgb(0xC9CED6)); box(NSRect(x: x - 30 * s, y: y - 40 * s, width: 60 * s, height: 80 * s), 4 * s, .white)
    for i in 0..<5 { box(NSRect(x: x - 20 * s, y: y + (-26 + CGFloat(i) * 12) * s, width: (i == 4 ? 24 : 40) * s, height: 4 * s), 2 * s, rgb(0xB4BBC6)) }
}
func cursor(_ p: NSPoint, _ press: CGFloat) {
    let k = 1.5 - 0.25 * press, path = NSBezierPath()
    for (i, q) in [(0, 0), (0, 17), (4, 13.5), (6.8, 20), (9.6, 18.8), (6.9, 12.6), (12.2, 12.4)].enumerated() { let v = NSPoint(x: p.x + CGFloat(q.0) * k, y: p.y + CGFloat(q.1) * k); if i == 0 { path.move(to: v) } else { path.line(to: v) } }
    path.close(); NSColor.white.setStroke(); path.lineWidth = 3; path.stroke(); NSColor.black.setFill(); path.fill()
}

let wipe = 4.6, alert = 5.6, click = 7.7, back = 7.9, show = 9.1, end = 11.6
func scene(_ t: Double) {
    NSGradient(starting: rgb(0x17233F), ending: rgb(0x0A1024))!.draw(in: NSRect(x: 0, y: 0, width: W, height: H), angle: 90)
    if t < end {
        // The folder
        let left = 330 - 240 * ease(t, alert - 0.3, 0.6), f = NSRect(x: left, y: 140, width: 620, height: 330)
        box(f, 14, rgb(0xF7F8FA), shadow: true)
        for (i, c) in [0xFF5F57, 0xFEBC2E, 0x28C840].enumerated() { rgb(c).setFill(); NSBezierPath(ovalIn: NSRect(x: f.minX + 18 + CGFloat(i) * 20, y: f.minY + 16, width: 12, height: 12)).fill() }
        text("Family Files", NSPoint(x: f.minX + 92, y: f.minY + 12), 16, rgb(0x22252B), .semibold)
        rgb(0xDADDE3).setFill(); NSRect(x: f.minX, y: f.minY + 44, width: f.width, height: 1).fill()
        let there = t < wipe ? 136 : t < back ? 5 : 136
        text("\(there) files", NSPoint(x: f.maxX - 92, y: f.minY + 13), 14, rgb(there == 136 ? 0x6A707C : 0xD92D20), .medium)
        for (i, item) in [("Photos", "120 files"), ("Invoices 2025", "12 files"), ("Recipes", "3 files"), ("Wedding speech.txt", "")].enumerated() {
            let x = f.minX + 90 + CGFloat(i) * 147, y = f.minY + 150, lost = i < 2
            let size = lost ? (t < back ? 1 - ease(t, wipe + Double(i) * 0.18, 0.25) : ease(t, back + Double(i) * 0.15, 0.35)) : 1
            if size > 0.02 { if i == 3 { page(x, y, size) } else { folder(x, y, size) } }
            text(i == 2 && t >= wipe + 0.4 && t < back ? "Misc" : item.0, NSPoint(x: x, y: y + 58), 14, rgb(0x22252B, size), .medium, center: true); text(item.1, NSPoint(x: x, y: y + 78), 12, rgb(0x6A707C, size), center: true)
        }
        // The chat
        let c = ease(t, 1.9)
        if c > 0 {
            let r = NSRect(x: left, y: 500 + 40 * (1 - c), width: 620, height: 150)
            box(r, 14, rgb(0x0C0F16, c), shadow: true)
            let ask = "> tidy up my family files", n = Int(max(0, (t - 2.2) * 26))
            text(String(ask.prefix(n)), NSPoint(x: r.minX + 26, y: r.minY + 24), 18, rgb(0xFFFFFF, c), .medium, mono: true)
            if t > 3.5 { text("Cleaning up…", NSPoint(x: r.minX + 26, y: r.minY + 60), 18, rgb(0x9AA4B8), mono: true) }
            if t > wipe + 0.4 { text("Done! Your folder is much tidier now.", NSPoint(x: r.minX + 26, y: r.minY + 96), 18, rgb(0x7EE2A8), mono: true) }
        }
        // The real alert
        let a = ease(t, alert, 0.45) * (1 - ease(t, click + 0.2, 0.3)), size = NSSize(width: 360 * 1.15, height: 360 * 1.15 * alarm.size.height / alarm.size.width)
        let at = NSRect(x: W - (size.width + 40) * a, y: 140, width: size.width, height: size.height)
        if a > 0.01 { image(alarm, at, 1, radius: 16) }
        if t > alert + 0.5 && t < show {
            let m = ease(t, alert + 0.7, 1.0), goal = NSPoint(x: W - 40 - size.width * 0.17, y: 140 + size.height * 0.83)
            cursor(NSPoint(x: 900 + (goal.x - 900) * m, y: 620 + (goal.y - 620) * m), t > click - 0.12 && t < click + 0.12 ? 1 : 0)
        }
        // The real window
        let w = ease(t, show, 0.5)
        if w > 0 { rgb(0x0D1530, 0.88 * w).setFill(); NSRect(x: 0, y: 0, width: W, height: H).fill(using: .sourceOver); image(window, NSRect(x: (W - 900) / 2, y: 118 + 640 * (1 - w), width: 900, height: 580), 1, radius: 24) }
    }
    let captions: [(Double, Double, String)] = [(0, 1.9, "Your folder. 136 files."), (1.9, wipe, "You ask an AI agent to tidy up."), (wipe, alert, "It deletes 132 of them."), (alert, click, "OhPhew notices."), (click, show, "One click."), (show, end, "Oh, phew. Everything is back.")]
    for (a, b, s) in captions where t >= a && t < b { text(s, NSPoint(x: W / 2, y: 44), 46, rgb(0xFFFFFF, a == 0 ? 1 : ease(t, a, 0.25)), .bold, center: true) }
    let e = ease(t, end, 0.5)
    if e > 0 {
        NSGradient(starting: rgb(0x17233F, e), ending: rgb(0x0A1024, e))!.draw(in: NSRect(x: 0, y: 0, width: W, height: H), angle: 90)
        image(icon, NSRect(x: W / 2 - 100, y: 120, width: 200, height: 200), e)
        text("OhPhew", NSPoint(x: W / 2, y: 330), 76, rgb(0xFFFFFF, e), .heavy, center: true)
        text("The undo button for when AI agents wipe your Mac's folders", NSPoint(x: W / 2, y: 440), 28, rgb(0xD6DEEF, e), .medium, center: true)
        text("Free and open source  ·  github.com/hongluu92/ohphew", NSPoint(x: W / 2, y: 500), 22, rgb(0x8FB8FF, e), .medium, center: true)
    }
}

try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
let only = CommandLine.arguments.dropFirst(3).compactMap(Double.init)  // for a quick look: only these seconds
DispatchQueue.concurrentPerform(iterations: Int(length * fps)) { i in
    guard only.isEmpty || only.contains(where: { Int($0 * fps) == i }) else { return }
    autoreleasepool {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W), pixelsHigh: Int(H), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let g = NSGraphicsContext(bitmapImageRep: rep)!.cgContext; g.translateBy(x: 0, y: H); g.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: g, flipped: true)
        scene(Double(i) / fps)
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: String(format: "%@/%04d.png", out, i)))
    }
}

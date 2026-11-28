// 生成 AppIcon.icns：swift scripts/dev/make-icon.swift && iconutil ...（见 scripts/dev/make-icon.sh）
import AppKit

func render(_ size: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = size
    // macOS 图标网格：圆角矩形占 ~80%
    let inset = s * 0.1
    let rect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let bg = NSBezierPath(roundedRect: rect, xRadius: s * 0.18, yRadius: s * 0.18)
    NSGradient(colors: [NSColor(red: 0.13, green: 0.14, blue: 0.20, alpha: 1), NSColor(red: 0.05, green: 0.06, blue: 0.09, alpha: 1)])!
        .draw(in: bg, angle: -90)

    // 三条进度条，对应三个 AI 的品牌色
    let colors = [NSColor(red: 0.85, green: 0.47, blue: 0.34, alpha: 1),
                  NSColor(red: 0.07, green: 0.64, blue: 0.50, alpha: 1),
                  NSColor(red: 0.27, green: 0.52, blue: 0.96, alpha: 1)]
    let fills: [CGFloat] = [0.78, 0.52, 0.34]
    let barW = rect.width * 0.64, barH = rect.height * 0.105, gap = rect.height * 0.085
    let x0 = rect.midX - barW / 2
    let totalH = barH * 3 + gap * 2
    var y = rect.midY + totalH / 2 - barH
    for i in 0..<3 {
        let track = NSBezierPath(roundedRect: NSRect(x: x0, y: y, width: barW, height: barH), xRadius: barH / 2, yRadius: barH / 2)
        NSColor.white.withAlphaComponent(0.12).setFill()
        track.fill()
        let fill = NSBezierPath(roundedRect: NSRect(x: x0, y: y, width: barW * fills[i], height: barH), xRadius: barH / 2, yRadius: barH / 2)
        NSGradient(colors: [colors[i].withAlphaComponent(0.8), colors[i]])!.draw(in: fill, angle: 0)
        y -= barH + gap
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = CGFloat(base * scale)
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        try! render(px).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(out)/\(name)"))
    }
}

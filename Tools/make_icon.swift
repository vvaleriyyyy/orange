// Рисует иконку приложения: чёрный скруглённый квадрат с красным кольцом-меню.
// Использование: swift Tools/make_icon.swift <папка для AppIcon.icns>
import AppKit

let outDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

let red = NSColor(red: 0.898, green: 0.247, blue: 0.259, alpha: 1)
let redDeep = NSColor(red: 0.56, green: 0.09, blue: 0.11, alpha: 1)

func draw(size: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let k = size / 1024

    // Подложка по сетке иконок macOS
    let plate = NSRect(x: 100 * k, y: 100 * k, width: 824 * k, height: 824 * k)
    let platePath = NSBezierPath(roundedRect: plate, xRadius: 185 * k, yRadius: 185 * k)
    NSGradient(colors: [NSColor(white: 0.11, alpha: 1), NSColor(red: 0.04, green: 0.025, blue: 0.03, alpha: 1)])!
        .draw(in: platePath, angle: -90)

    let c = NSPoint(x: 512 * k, y: 512 * k)
    NSGraphicsContext.saveGraphicsState()
    platePath.addClip()
    NSGradient(colors: [red.withAlphaComponent(0.45), red.withAlphaComponent(0)])!
        .draw(fromCenter: c, radius: 0, toCenter: c, radius: 420 * k, options: [])
    NSGraphicsContext.restoreGraphicsState()

    // Сектора кольца, верхний подсвечен
    let count = 6
    let inner = 150 * k, outer = 300 * k
    for i in 0..<count {
        let step = 360.0 / Double(count)
        let start = 90 - step / 2 - step * Double(i) + 2.5
        let end = start + step - 5
        let p = NSBezierPath()
        p.appendArc(withCenter: c, radius: outer, startAngle: start, endAngle: end)
        p.appendArc(withCenter: c, radius: inner, startAngle: end, endAngle: start, clockwise: true)
        p.close()
        if i == 0 {
            NSGradient(colors: [red, redDeep])!.draw(in: p, angle: -90)
        } else {
            NSColor(red: 0.16, green: 0.09, blue: 0.1, alpha: 1).setFill()
            p.fill()
        }
    }

    let dot = NSBezierPath(ovalIn: NSRect(x: c.x - 105 * k, y: c.y - 105 * k, width: 210 * k, height: 210 * k))
    NSColor(red: 0.12, green: 0.075, blue: 0.08, alpha: 1).setFill()
    dot.fill()
    red.withAlphaComponent(0.7).setStroke()
    dot.lineWidth = 6 * k
    dot.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        let data = draw(size: CGFloat(base * scale)).representation(using: .png, properties: [:])!
        try! data.write(to: iconset.appendingPathComponent(name))
    }
}

let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconset.path, "-o", outDir.appendingPathComponent("AppIcon.icns").path]
try! task.run()
task.waitUntilExit()
print("AppIcon.icns готов")

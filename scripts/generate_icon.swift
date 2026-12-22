import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate_icon.swift <output.icns>\n", stderr)
    exit(1)
}

let outputICNS = URL(fileURLWithPath: CommandLine.arguments[1])
let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("AgentPermHost.iconset")
try? FileManager.default.removeItem(at: tempDir)
try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

func renderIcon(size: Int) -> Data {
    let s = CGFloat(size)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // Background rounded square (macOS app icon proportions)
    let pad = s * 0.08
    let rect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let radius = s * 0.20
    let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    // Gradient dark slate -> deep teal/blue
    let gradColors = [
        CGColor(red: 0.07, green: 0.14, blue: 0.26, alpha: 1.0),
        CGColor(red: 0.06, green: 0.42, blue: 0.56, alpha: 1.0)
    ] as CFArray
    let gradient = CGGradient(colorsSpace: colorSpace, colors: gradColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 0), end: CGPoint(x: s, y: s), options: [])
    ctx.restoreGState()

    // Subtle border
    ctx.addPath(bgPath)
    ctx.setStrokeColor(CGColor(red: 0.45, green: 0.85, blue: 0.96, alpha: 0.35))
    ctx.setLineWidth(max(1.0, s * 0.015))
    ctx.strokePath()

    // Shield path
    let cx = s * 0.5
    let shieldTop = s * 0.78
    let shieldBot = s * 0.22
    let shieldMid = s * 0.52
    let halfW = s * 0.26

    let shield = CGMutablePath()
    shield.move(to: CGPoint(x: cx, y: shieldTop))
    shield.addLine(to: CGPoint(x: cx + halfW, y: s * 0.68))
    shield.addLine(to: CGPoint(x: cx + halfW, y: shieldMid))
    shield.addCurve(
        to: CGPoint(x: cx, y: shieldBot),
        control1: CGPoint(x: cx + halfW, y: s * 0.35),
        control2: CGPoint(x: cx + s * 0.14, y: s * 0.26)
    )
    shield.addCurve(
        to: CGPoint(x: cx - halfW, y: shieldMid),
        control1: CGPoint(x: cx - s * 0.14, y: s * 0.26),
        control2: CGPoint(x: cx - halfW, y: s * 0.35)
    )
    shield.addLine(to: CGPoint(x: cx - halfW, y: s * 0.68))
    shield.closeSubpath()

    ctx.addPath(shield)
    ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.16))
    ctx.fillPath()
    ctx.addPath(shield)
    ctx.setStrokeColor(CGColor(red: 0.58, green: 0.96, blue: 0.82, alpha: 0.95))
    ctx.setLineWidth(max(1.5, s * 0.032))
    ctx.setLineJoin(.round)
    ctx.strokePath()

    // Terminal prompt chevron ">_" inside shield
    ctx.setStrokeColor(CGColor(red: 0.92, green: 0.99, blue: 0.96, alpha: 1.0))
    ctx.setLineWidth(max(1.5, s * 0.038))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    let chev = CGMutablePath()
    chev.move(to: CGPoint(x: cx - s * 0.12, y: s * 0.58))
    chev.addLine(to: CGPoint(x: cx - s * 0.02, y: s * 0.50))
    chev.addLine(to: CGPoint(x: cx - s * 0.12, y: s * 0.42))
    ctx.addPath(chev)
    ctx.strokePath()

    let bar = CGMutablePath()
    bar.move(to: CGPoint(x: cx + s * 0.02, y: s * 0.42))
    bar.addLine(to: CGPoint(x: cx + s * 0.13, y: s * 0.42))
    ctx.addPath(bar)
    ctx.strokePath()

    let img = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: img)
    return rep.representation(using: .png, properties: [:])!
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (filename, px) in specs {
    let png = renderIcon(size: px)
    try png.write(to: tempDir.appendingPathComponent(filename))
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", tempDir.path, "-o", outputICNS.path]
try proc.run()
proc.waitUntilExit()
guard proc.terminationStatus == 0 else {
    fputs("iconutil failed\n", stderr)
    exit(1)
}
try? FileManager.default.removeItem(at: tempDir)
print("Generated icon: \(outputICNS.path)")

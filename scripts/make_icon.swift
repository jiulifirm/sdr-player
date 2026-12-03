import AppKit
import CoreGraphics
import Foundation

/// Generates a macOS squircle icon set and compiles it to Resources/AppIcon.icns via iconutil.
func drawIcon(size: Int) -> NSBitmapImageRep {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext

    // Standard macOS icon inset (~9.8% margin, 22.5% corner radius of body)
    let pad = s * 0.095
    let rect = CGRect(x: pad, y: pad, width: s - 2 * pad, height: s - 2 * pad)
    let radius = rect.width * 0.225
    let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    // Deep slate gradient background
    let cs = CGColorSpaceCreateDeviceRGB()
    let bgColors = [
        CGColor(red: 0.11, green: 0.14, blue: 0.20, alpha: 1.0),
        CGColor(red: 0.04, green: 0.05, blue: 0.08, alpha: 1.0),
    ] as CFArray
    let bgGrad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(bgGrad, start: CGPoint(x: s * 0.5, y: rect.maxY), end: CGPoint(x: s * 0.5, y: rect.minY), options: [])

    // Subtle graticule lines
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.06))
    ctx.setLineWidth(max(1, s * 0.004))
    for i in 1...4 {
        let y = rect.minY + rect.height * CGFloat(i) / 5.0
        ctx.move(to: CGPoint(x: rect.minX, y: y))
        ctx.addLine(to: CGPoint(x: rect.maxX, y: y))
        let x = rect.minX + rect.width * CGFloat(i) / 5.0
        ctx.move(to: CGPoint(x: x, y: rect.minY))
        ctx.addLine(to: CGPoint(x: x, y: rect.maxY))
    }
    ctx.strokePath()

    // Passband highlight bar around center-right peak
    let tuneX = rect.minX + rect.width * 0.56
    let pbW = rect.width * 0.14
    ctx.setFillColor(CGColor(red: 1.0, green: 0.62, blue: 0.15, alpha: 0.14))
    ctx.fill(CGRect(x: tuneX - pbW / 2, y: rect.minY, width: pbW, height: rect.height))

    // Waterfall glow strip in lower 34%
    let wfTop = rect.minY + rect.height * 0.34
    for col in 0..<80 {
        let u = CGFloat(col) / 80.0
        let x = rect.minX + u * rect.width
        let w = rect.width / 80.0 + 1
        let d1 = (u - 0.56) / 0.065
        let d2 = (u - 0.27) / 0.04
        let intensity = min(1.0, exp(-d1 * d1) * 0.95 + exp(-d2 * d2) * 0.55 + 0.08)
        let r = min(1.0, max(0, (intensity - 0.35) * 2.0))
        let g = min(1.0, intensity * 0.85)
        let b = min(1.0, 0.25 + (1.0 - abs(intensity - 0.45)) * 0.75)
        ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 0.55))
        ctx.fill(CGRect(x: x, y: rect.minY, width: w, height: wfTop - rect.minY))
    }

    // Spectrum curve above wfTop
    let specBase = wfTop + rect.height * 0.06
    let specAmp = rect.height * 0.46
    let steps = 160
    let fillPath = CGMutablePath()
    let strokePath = CGMutablePath()
    fillPath.move(to: CGPoint(x: rect.minX, y: wfTop))
    for i in 0...steps {
        let u = CGFloat(i) / CGFloat(steps)
        let x = rect.minX + u * rect.width
        let d1 = (u - 0.56) / 0.055
        let d2 = (u - 0.27) / 0.032
        let d3 = (u - 0.78) / 0.025
        let ripple = 0.025 * sin(u * 42.0) * cos(u * 17.0)
        let h = exp(-d1 * d1) * 0.92 + exp(-d2 * d2) * 0.48 + exp(-d3 * d3) * 0.25 + ripple
        let y = specBase + max(0, h) * specAmp
        let pt = CGPoint(x: x, y: y)
        if i == 0 { strokePath.move(to: pt) } else { strokePath.addLine(to: pt) }
        fillPath.addLine(to: pt)
    }
    fillPath.addLine(to: CGPoint(x: rect.maxX, y: wfTop))
    fillPath.closeSubpath()

    ctx.saveGState()
    ctx.addPath(fillPath)
    ctx.clip()
    let specColors = [
        CGColor(red: 0.35, green: 0.90, blue: 1.00, alpha: 0.55),
        CGColor(red: 0.20, green: 0.65, blue: 0.95, alpha: 0.05),
    ] as CFArray
    let specGrad = CGGradient(colorsSpace: cs, colors: specColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(specGrad, start: CGPoint(x: 0, y: rect.maxY), end: CGPoint(x: 0, y: wfTop), options: [])
    ctx.restoreGState()

    // Glowing cyan spectrum line
    ctx.addPath(strokePath)
    ctx.setStrokeColor(CGColor(red: 0.45, green: 0.95, blue: 0.90, alpha: 1.0))
    ctx.setLineWidth(max(1.5, s * 0.022))
    ctx.setLineJoin(.round)
    ctx.strokePath()

    // Divider line between spectrum and waterfall
    ctx.setStrokeColor(CGColor(red: 0.45, green: 0.75, blue: 1.0, alpha: 0.55))
    ctx.setLineWidth(max(1, s * 0.008))
    ctx.move(to: CGPoint(x: rect.minX, y: wfTop))
    ctx.addLine(to: CGPoint(x: rect.maxX, y: wfTop))
    ctx.strokePath()

    // Amber tuning needle
    ctx.setStrokeColor(CGColor(red: 1.0, green: 0.62, blue: 0.15, alpha: 0.95))
    ctx.setLineWidth(max(1.5, s * 0.016))
    ctx.move(to: CGPoint(x: tuneX, y: rect.minY))
    ctx.addLine(to: CGPoint(x: tuneX, y: rect.maxY))
    ctx.strokePath()

    ctx.restoreGState()

    // Subtle inner rim stroke
    ctx.addPath(bgPath)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
    ctx.setLineWidth(max(1, s * 0.01))
    ctx.strokePath()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let outDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources")
let iconset = outDir.appendingPathComponent("AppIcon.iconset", isDirectory: true)
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]
for (name, px) in specs {
    let rep = drawIcon(size: px)
    let data = rep.representation(using: .png, properties: [:])!
    try data.write(to: iconset.appendingPathComponent(name))
}

let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", outDir.appendingPathComponent("AppIcon.icns").path]
try p.run()
p.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)
guard p.terminationStatus == 0 else { exit(p.terminationStatus) }

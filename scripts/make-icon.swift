#!/usr/bin/env swift
// Generates Recalld's multi-resolution macOS AppIcon.icns using only AppKit + iconutil.
import AppKit
import Foundation

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: make-icon.swift <output.icns>\n", stderr)
    exit(2)
}

let outputURL = URL(filePath: CommandLine.arguments[1])
let tempDir = FileManager.default.temporaryDirectory.appending(path: "recalld-icon-\(UUID().uuidString)")
let iconsetDir = tempDir.appending(path: "AppIcon.iconset")
try FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tempDir) }

func renderIcon(pixels: Int) throws -> Data {
    guard
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
    else {
        throw NSError(domain: "MakeIcon", code: 1)
    }
    rep.size = NSSize(width: pixels, height: pixels)

    NSGraphicsContext.saveGraphicsState()
    guard let gc = NSGraphicsContext(bitmapImageRep: rep) else { throw NSError(domain: "MakeIcon", code: 2) }
    NSGraphicsContext.current = gc
    let ctx = gc.cgContext
    let s = CGFloat(pixels)

    // macOS HIG squircle inset (~10% padding for drop shadow & visual balance)
    let inset = s * 0.095
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225
    let squircle = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Soft outer drop shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.022), blur: s * 0.055,
        color: CGColor(red: 0.02, green: 0.04, blue: 0.14, alpha: 0.45))
    ctx.addPath(squircle)
    ctx.setFillColor(CGColor(red: 0.10, green: 0.13, blue: 0.28, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to squircle for rich dark-indigo -> electric-cobalt liquid glass gradient
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    let space = CGColorSpaceCreateDeviceRGB()
    let bgColors = [
        CGColor(red: 0.36, green: 0.29, blue: 0.96, alpha: 1),  // luminous indigo top-left
        CGColor(red: 0.16, green: 0.42, blue: 0.98, alpha: 1),  // electric cobalt mid
        CGColor(red: 0.07, green: 0.12, blue: 0.32, alpha: 1),  // deep midnight bottom-right
    ] as CFArray
    if let grad = CGGradient(colorsSpace: space, colors: bgColors, locations: [0.0, 0.52, 1.0]) {
        ctx.drawLinearGradient(
            grad, start: CGPoint(x: rect.minX, y: rect.maxY), end: CGPoint(x: rect.maxX, y: rect.minY), options: [])
    }

    // Subtle top-left radial glow (Liquid Glass light catch)
    let glowColors = [
        CGColor(red: 0.65, green: 0.85, blue: 1.0, alpha: 0.42),
        CGColor(red: 0.45, green: 0.65, blue: 1.0, alpha: 0.0),
    ] as CFArray
    if let glow = CGGradient(colorsSpace: space, colors: glowColors, locations: [0.0, 1.0]) {
        let center = CGPoint(x: rect.minX + rect.width * 0.28, y: rect.maxY - rect.height * 0.20)
        ctx.drawRadialGradient(glow, startCenter: center, startRadius: 0, endCenter: center, endRadius: rect.width * 0.72, options: [])
    }

    // Concentric subtle glass ring behind emblem
    let ringCenter = CGPoint(x: rect.midX, y: rect.midY)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.14))
    ctx.setLineWidth(max(1, s * 0.014))
    ctx.addArc(center: ringCenter, radius: rect.width * 0.34, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.strokePath()

    // Crisp inner specular rim
    ctx.addPath(squircle)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.28))
    ctx.setLineWidth(max(1, s * 0.018))
    ctx.strokePath()

    // Draw crisp SF Symbol `sparkle.magnifyingglass` centered in white with soft glow
    let pointSize = rect.width * 0.44
    let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        .applying(.init(paletteColors: [.white]))
    if let symbol = NSImage(systemSymbolName: "sparkle.magnifyingglass", accessibilityDescription: nil)?
        .withSymbolConfiguration(config)
    {
        let symSize = symbol.size
        let maxDim = max(symSize.width, symSize.height)
        let targetDim = rect.width * 0.54
        let scale = maxDim > 0 ? targetDim / maxDim : 1
        let drawSize = NSSize(width: symSize.width * scale, height: symSize.height * scale)
        let drawRect = NSRect(
            x: rect.midX - drawSize.width / 2, y: rect.midY - drawSize.height / 2,
            width: drawSize.width, height: drawSize.height)
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.04,
            color: CGColor(red: 0.05, green: 0.12, blue: 0.38, alpha: 0.55))
        symbol.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        ctx.restoreGState()
    }

    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()

    guard let png = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "MakeIcon", code: 3)
    }
    return png
}

let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (name, px) in sizes {
    let data = try renderIcon(pixels: px)
    try data.write(to: iconsetDir.appending(path: name))
}

let proc = Process()
proc.executableURL = URL(filePath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", "-o", outputURL.path, iconsetDir.path]
try proc.run()
proc.waitUntilExit()
guard proc.terminationStatus == 0 else {
    fputs("iconutil failed with status \(proc.terminationStatus)\n", stderr)
    exit(1)
}

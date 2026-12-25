#!/usr/bin/env swift
// Generates Recalld's multi-resolution macOS AppIcon.icns from assets/icon.png using only AppKit + iconutil.
import AppKit
import Foundation

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: make-icon.swift <output.icns>\n", stderr)
    exit(2)
}

let outputURL = URL(filePath: CommandLine.arguments[1])
let scriptDir = URL(filePath: CommandLine.arguments[0]).standardizedFileURL.deletingLastPathComponent()
let masterURL = scriptDir.deletingLastPathComponent().appending(path: "assets/icon.png")

guard let masterImage = NSImage(contentsOf: masterURL),
      let masterCG = masterImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
else {
    fputs("Failed to load master icon at \(masterURL.path)\n", stderr)
    exit(1)
}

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
    ctx.interpolationQuality = .high
    ctx.draw(masterCG, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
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

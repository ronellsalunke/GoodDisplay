#!/usr/bin/env swift

import AppKit
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: make-icon.swift <output.iconset>\n".utf8))
    exit(1)
}

let outputDirectory = URL(fileURLWithPath: arguments[1])
try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

let variants: [(String, Int)] = [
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

func render(size: Int) throws -> Data {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw NSError(domain: "GoodDisplayIcon", code: 1)
    }

    let scale = CGFloat(size)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)

    let inset = scale * 0.055
    let rect = NSRect(x: inset, y: inset, width: scale - inset * 2, height: scale - inset * 2)
    let background = NSBezierPath(roundedRect: rect, xRadius: scale * 0.225, yRadius: scale * 0.225)
    let gradient = NSGradient(colors: [
        NSColor(srgbRed: 0.18, green: 0.36, blue: 0.95, alpha: 1),
        NSColor(srgbRed: 0.08, green: 0.66, blue: 0.80, alpha: 1)
    ])
    gradient?.draw(in: background, angle: -70)

    let highlight = NSBezierPath(roundedRect: rect.insetBy(dx: scale * 0.006, dy: scale * 0.006),
                                 xRadius: scale * 0.22, yRadius: scale * 0.22)
    NSColor.white.withAlphaComponent(0.14).setStroke()
    highlight.lineWidth = max(1, scale * 0.006)
    highlight.stroke()

    let symbolConfiguration = NSImage.SymbolConfiguration(paletteColors: [.white])
        .applying(NSImage.SymbolConfiguration(pointSize: scale * 0.46, weight: .medium))
    if let symbol = NSImage(systemSymbolName: "display", accessibilityDescription: nil)?
        .withSymbolConfiguration(symbolConfiguration) {
        let symbolSize = symbol.size
        let origin = NSPoint(
            x: (scale - symbolSize.width) / 2,
            y: (scale - symbolSize.height) / 2
        )
        symbol.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1)
    }

    NSGraphicsContext.restoreGraphicsState()

    guard let data = bitmap.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "GoodDisplayIcon", code: 2)
    }
    return data
}

for (name, size) in variants {
    let data = try render(size: size)
    try data.write(to: outputDirectory.appendingPathComponent(name))
}

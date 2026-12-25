#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Generates a crisp native macOS squircle AppIcon.iconset using CoreGraphics
guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-icon.swift <output-iconset-dir>\n", stderr)
    exit(1)
}

let outputDir = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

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
    ("icon_512x512@2x.png", 1024),
]

func renderIcon(size: Int) -> Data? {
    let s = CGFloat(size)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // macOS icon padding & squircle-like rounded rect
    let inset = s * 0.085
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225
    let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Deep studio navy-to-indigo gradient background
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let bgColors = [
        CGColor(red: 0.06, green: 0.09, blue: 0.18, alpha: 1.0),
        CGColor(red: 0.10, green: 0.16, blue: 0.34, alpha: 1.0),
        CGColor(red: 0.07, green: 0.22, blue: 0.38, alpha: 1.0),
    ] as CFArray
    if let grad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 0.55, 1.0]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: rect.minX, y: rect.maxY),
            end: CGPoint(x: rect.maxX, y: rect.minY),
            options: []
        )
    }

    // Subtle radial cyan glow in center
    let glowColors = [
        CGColor(red: 0.18, green: 0.85, blue: 0.96, alpha: 0.28),
        CGColor(red: 0.18, green: 0.85, blue: 0.96, alpha: 0.0),
    ] as CFArray
    if let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
        let center = CGPoint(x: s * 0.5, y: s * 0.48)
        ctx.drawRadialGradient(glow, startCenter: center, startRadius: 0, endCenter: center, endRadius: rect.width * 0.52, options: [])
    }
    ctx.restoreGState()

    // Crisp glass window frame inside icon
    let winRect = CGRect(
        x: rect.minX + rect.width * 0.14,
        y: rect.minY + rect.height * 0.17,
        width: rect.width * 0.72,
        height: rect.height * 0.66
    )
    let winRadius = rect.width * 0.085
    let winPath = CGPath(roundedRect: winRect, cornerWidth: winRadius, cornerHeight: winRadius, transform: nil)

    ctx.saveGState()
    ctx.addPath(winPath)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.08))
    ctx.fillPath()

    ctx.addPath(winPath)
    ctx.setStrokeColor(CGColor(red: 0.55, green: 0.86, blue: 1.0, alpha: 0.55))
    ctx.setLineWidth(max(1.0, s * 0.018))
    ctx.strokePath()
    ctx.restoreGState()

    // Traffic light dots on the mini window
    let dotY = winRect.maxY - winRect.height * 0.13
    let dotR = max(1.0, s * 0.022)
    let dotX0 = winRect.minX + winRect.width * 0.11
    let dotSpacing = dotR * 3.1
    let dotColors: [CGColor] = [
        CGColor(red: 1.0, green: 0.37, blue: 0.34, alpha: 0.95),
        CGColor(red: 1.0, green: 0.74, blue: 0.18, alpha: 0.95),
        CGColor(red: 0.16, green: 0.80, blue: 0.34, alpha: 0.95),
    ]
    for (idx, color) in dotColors.enumerated() {
        let cx = dotX0 + CGFloat(idx) * dotSpacing
        ctx.setFillColor(color)
        ctx.fillEllipse(in: CGRect(x: cx - dotR, y: dotY - dotR, width: dotR * 2, height: dotR * 2))
    }

    // Vibrant audio waveform bars emerging inside the window
    let heights: [CGFloat] = [0.16, 0.34, 0.56, 0.42, 0.66, 0.48, 0.28, 0.16]
    let barCount = heights.count
    let waveWidth = winRect.width * 0.74
    let step = waveWidth / CGFloat(barCount)
    let barW = step * 0.54
    let baseY = winRect.minY + winRect.height * 0.44
    let startX = winRect.midX - waveWidth / 2 + (step - barW) / 2

    for (idx, hFactor) in heights.enumerated() {
        let barH = winRect.height * hFactor * 0.76
        let bx = startX + CGFloat(idx) * step
        let by = baseY - barH / 2
        let barRect = CGRect(x: bx, y: by, width: barW, height: barH)
        let barPath = CGPath(roundedRect: barRect, cornerWidth: barW / 2, cornerHeight: barW / 2, transform: nil)

        ctx.saveGState()
        ctx.addPath(barPath)
        ctx.clip()
        let barColors = [
            CGColor(red: 0.19, green: 0.92, blue: 0.85, alpha: 1.0),
            CGColor(red: 0.25, green: 0.63, blue: 1.0, alpha: 1.0),
        ] as CFArray
        if let barGrad = CGGradient(colorsSpace: colorSpace, colors: barColors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                barGrad,
                start: CGPoint(x: bx, y: by + barH),
                end: CGPoint(x: bx, y: by),
                options: []
            )
        }
        ctx.restoreGState()
    }

    // Outer subtle rim highlight
    ctx.addPath(bgPath)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
    ctx.setLineWidth(max(1.0, s * 0.008))
    ctx.strokePath()

    guard let cgImage = ctx.makeImage() else { return nil }
    let rep = NSBitmapImageRep(cgImage: cgImage)
    return rep.representation(using: .png, properties: [:])
}

for (name, size) in specs {
    if let data = renderIcon(size: size) {
        try data.write(to: outputDir.appendingPathComponent(name))
    }
}

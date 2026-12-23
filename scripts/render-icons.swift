#!/usr/bin/env swift
// Renders the app icons from Brand/icon.svg, the Krotri mark on its Heather tile with the framing
// of the Android app's icon. Run on a Mac from the repository root: swift scripts/render-icons.swift
import AppKit

let master = try String(contentsOfFile: "Brand/icon.svg", encoding: .utf8)

/// `tile`, `mark` and `back` recolour the master. `back` is the mark at 52% over the tile, written as
/// a solid colour because AppKit's SVG renderer ignores `fill-opacity`. A rounded icon has clear corners; any other is opaque.
func render(_ path: String, _ size: Int, tile: String = "#5b4482", mark: String = "#ffffff", back: String = "#b0a5c3", rounded: Bool = false) throws {
    let svg = master.replacingOccurrences(of: "#5b4482", with: tile).replacingOccurrences(of: "#ffffff", with: mark)
        .replacingOccurrences(of: "#b0a5c3", with: back)
    guard let image = NSImage(data: Data(svg.utf8)),
          let context = CGContext(
              data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
              space: CGColorSpace(name: CGColorSpace.sRGB)!,
              bitmapInfo: (rounded ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue
          )
    else { fatalError("cannot render \(path)") }
    let bounds = CGRect(x: 0, y: 0, width: size, height: size)
    if rounded {
        let radius = CGFloat(size) * 14 / 64
        context.addPath(CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.clip()
    }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    image.draw(in: bounds)
    let png = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
    try png.write(to: URL(fileURLWithPath: path))
}

let icons = "KyPost/Assets.xcassets/AppIcon.appiconset/"
try render(icons + "ios-1024.png", 1024)
// Heather Dark's background and accent.
try render(icons + "ios-dark-1024.png", 1024, tile: "#1e212b", mark: "#baa6e3", back: "#6f668b")
// Grayscale: iOS tints it.
try render(icons + "ios-tinted-1024.png", 1024, tile: "#000000", back: "#858585")
for size in [16, 32, 64, 128, 256, 512, 1024] { try render(icons + "mac-\(size).png", size, rounded: true) }

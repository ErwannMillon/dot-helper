// Draws the app icon: the Mac helper's mark (dark disc, five white bars) on a full-bleed
// light square, which iOS masks to its own shape. Run: swift MakeIcon.swift
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Foundation

let n = 1024
let canvas = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 4 * n,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
canvas.setFillColor(CGColor(gray: 0.97, alpha: 1))
canvas.fill(CGRect(x: 0, y: 0, width: n, height: n))
canvas.setFillColor(CGColor(gray: 0.075, alpha: 1))
canvas.fillEllipse(in: CGRect(x: 172, y: 172, width: 680, height: 680))
canvas.setStrokeColor(CGColor(gray: 1, alpha: 1))
canvas.setLineWidth(44)
canvas.setLineCap(.round)
for (i, h) in [CGFloat(72), 181, 311, 214, 93].enumerated() {
    let x = 512 + CGFloat(i - 2) * 84
    canvas.move(to: CGPoint(x: x, y: 512 - h / 2))
    canvas.addLine(to: CGPoint(x: x, y: 512 + h / 2))
    canvas.strokePath()
}
let url = URL(fileURLWithPath: "App/Assets.xcassets/AppIcon.appiconset/icon-1024.png")
let out = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(out, canvas.makeImage()!, nil)
precondition(CGImageDestinationFinalize(out))

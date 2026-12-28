import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Foundation

let folder = URL(fileURLWithPath: "dist/Dot.iconset")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let n = size * scale
        let file = "icon_\(size)x\(size)" + (scale == 1 ? "" : "@2x") + ".png"
        let canvas = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8,
                               bytesPerRow: 4 * n, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        canvas.scaleBy(x: CGFloat(n) / 1024, y: CGFloat(n) / 1024)
        let shape = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                           cornerWidth: 189, cornerHeight: 189, transform: nil)
        canvas.setShadow(offset: CGSize(width: 0, height: -CGFloat(n) * 0.012),
                         blur: CGFloat(n) * 0.03, color: CGColor(gray: 0, alpha: 0.18))
        canvas.setFillColor(CGColor(gray: 1, alpha: 1))
        canvas.addPath(shape)
        canvas.fillPath()
        canvas.setShadow(offset: .zero, blur: 0)
        canvas.setFillColor(CGColor(gray: 0.075, alpha: 1))
        canvas.fillEllipse(in: CGRect(x: 206, y: 206, width: 612, height: 612))
        canvas.setStrokeColor(CGColor(gray: 1, alpha: 1))
        canvas.setLineWidth(40)
        canvas.setLineCap(.round)
        for (i, h) in [CGFloat(65), 163, 280, 193, 84].enumerated() {
            let x = 512 + CGFloat(i - 2) * 76
            canvas.move(to: CGPoint(x: x, y: 512 - h / 2))
            canvas.addLine(to: CGPoint(x: x, y: 512 + h / 2))
            canvas.strokePath()
        }
        let url = folder.appendingPathComponent(file)
        let out = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(out, canvas.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(out))
    }
}

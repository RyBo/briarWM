import AppKit

/// Writes the PNGs `iconutil` turns into briarWM.icns. Run through `make app`.
@main enum RenderIcon {
    static func main() throws {
        let out = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for points in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
                try png(pixels: points * scale).write(to: out.appendingPathComponent(name))
            }
        }
    }

    static func png(pixels: Int) -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)

        // Apple's icon grid: an 824pt rounded square centred in 1024, with a soft shadow.
        let body = CGRect(x: 100, y: 100, width: 824, height: 824)
        let shape = CGPath(roundedRect: body, cornerWidth: 186, cornerHeight: 186, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -10 * CGFloat(pixels) / 1024), blur: 24 * CGFloat(pixels) / 1024,
                      color: CGColor(gray: 0, alpha: 0.35))
        ctx.addPath(shape)
        ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.16, blue: 0.13, alpha: 1))
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(shape)
        ctx.clip()
        let colors = [CGColor(srgbRed: 0.14, green: 0.27, blue: 0.21, alpha: 1),
                      CGColor(srgbRed: 0.05, green: 0.11, blue: 0.09, alpha: 1)] as CFArray
        ctx.drawLinearGradient(CGGradient(colorsSpace: space, colors: colors, locations: [0, 1])!,
                               start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
        ctx.restoreGState()

        let ink = CGColor(srgbRed: 0.61, green: 0.88, blue: 0.69, alpha: 1)
        ctx.setFillColor(ink)
        ctx.setStrokeColor(ink)
        BrandMark.draw(in: ctx, rect: body.insetBy(dx: 140, dy: 140))
        return NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
    }
}

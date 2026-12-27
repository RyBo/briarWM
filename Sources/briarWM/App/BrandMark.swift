import CoreGraphics

/// The briarWM mark: a briar stem that forks into two panes, so it is a binary split drawn as
/// a plant. One set of shapes for both the menu bar and the app icon (`scripts/render-icon.swift`).
enum BrandMark {
    /// Side of the square the shapes are drawn in.
    static let gridSize: CGFloat = 18

    /// Fill the mark into `rect` with the context's current fill and stroke colors.
    /// Works in a y-up context, which is what AppKit image drawing and bitmap contexts use.
    static func draw(in ctx: CGContext, rect: CGRect) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: rect.width / gridSize, y: -rect.height / gridSize)   // now y-down, 18x18

        // Panes.
        for x in [1.6, 10.4] as [CGFloat] {
            ctx.addPath(CGPath(roundedRect: CGRect(x: x, y: 1.6, width: 6, height: 5.8),
                               cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
        }
        // Thorn.
        ctx.move(to: CGPoint(x: 9.2, y: 15))
        ctx.addLine(to: CGPoint(x: 12.6, y: 12.9))
        ctx.addLine(to: CGPoint(x: 9.2, y: 12.6))
        ctx.closePath()
        ctx.fillPath()

        // Stem and fork.
        ctx.setLineWidth(1.6)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.move(to: CGPoint(x: 9, y: 16.4))
        ctx.addLine(to: CGPoint(x: 9, y: 11))
        ctx.move(to: CGPoint(x: 4.8, y: 7.3))
        ctx.addLine(to: CGPoint(x: 9, y: 11))
        ctx.addLine(to: CGPoint(x: 13.2, y: 7.3))
        ctx.strokePath()
    }
}

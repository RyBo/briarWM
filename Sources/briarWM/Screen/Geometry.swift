import CoreGraphics

/// Coordinate conversion between Cocoa (NSScreen) and Accessibility spaces.
///
/// - Cocoa: origin bottom-left of the primary display, y increases upward.
/// - AX:    origin top-left of the primary display, y increases downward.
///
/// `primaryHeight` is the height of the screen whose Cocoa frame origin is (0, 0)
/// — i.e. `NSScreen.screens.first`, NOT `NSScreen.main`.
enum Geometry {

    /// Cocoa rect → AX rect. The flip is its own inverse, so this one function covers
    /// both directions (production only ever converts Cocoa → AX, once, at the
    /// NSScreen boundary in `ScreenManager`).
    static func cocoaToAX(_ rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX,
               y: primaryHeight - rect.maxY,
               width: rect.width,
               height: rect.height)
    }

    /// Where to put a window of `size` that belongs to a workspace that isn't showing (AX coords).
    ///
    /// macOS never lets a window leave the screen altogether: it keeps the title bar's height
    /// above the bottom edge. Sideways it allows all but one pixel, so a bottom corner leaves a
    /// strip one pixel wide. The window hangs over the side, which must not be where the next
    /// monitor begins. `home` is tried first, then every other monitor. The window joins the
    /// macOS desktop of the monitor it ends up on, so `covered` ones, which show a fullscreen
    /// window, are no place for it.
    static func hidingSpot(for size: CGSize, home: CGRect, monitors: [CGRect], avoiding covered: [CGRect] = []) -> CGPoint {
        var best: (spot: CGPoint, showing: CGFloat)?
        for m in [home] + monitors.filter({ $0 != home && !covered.contains($0) }) {
            for x in [m.maxX - 1, m.minX + 1 - size.width] {
                let lands = CGRect(x: x, y: m.maxY - keptTitleBar, width: size.width, height: size.height)
                let showing = monitors.reduce(CGFloat(0)) { sum, monitor in
                    let part = monitor.intersection(lands)
                    return sum + (part.isNull ? 0 : part.width * part.height)
                }
                if showing < (best?.showing ?? .infinity) { best = (CGPoint(x: x, y: m.maxY - 1), showing) }
            }
        }
        return best?.spot ?? home.origin
    }

    /// Roughly what macOS keeps on screen. Only used to compare corners.
    private static let keptTitleBar: CGFloat = 28

    /// Whether so little of `frame` is on any monitor that nobody can see or click it.
    static func isOutOfSight(_ frame: CGRect, monitors: [CGRect]) -> Bool {
        monitors.allSatisfy { m in
            let part = m.intersection(frame)
            return part.isNull || min(part.width, part.height) <= 2
        }
    }

    /// Bottom-center origin (Cocoa coords) for a HUD panel of `size` inside `visibleFrame`,
    /// sitting `bottomOffset` points above the frame's bottom edge — the classic macOS
    /// volume-bezel zone. x is rounded so the panel lands on a whole point and its text
    /// stays crisp.
    static func hudOrigin(size: CGSize, visibleFrame: CGRect, bottomOffset: CGFloat) -> CGPoint {
        CGPoint(x: (visibleFrame.midX - size.width / 2).rounded(),
                y: visibleFrame.minY + bottomOffset)
    }
}

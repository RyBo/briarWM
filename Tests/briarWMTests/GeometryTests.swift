import Testing
import Foundation
@testable import briarWM

@Suite struct GeometryTests {

    @Test func flipsAroundPrimaryHeight() {
        let h: CGFloat = 1080
        let cocoa = CGRect(x: 100, y: 200, width: 400, height: 300)
        let ax = Geometry.cocoaToAX(cocoa, primaryHeight: h)
        #expect(approx(ax.minX, 100))
        #expect(approx(ax.minY, h - cocoa.maxY))     // top = H - cocoa.maxY
        #expect(approx(ax.width, 400) && approx(ax.height, 300))
    }

    @Test func transformIsItsOwnInverse() {
        let h: CGFloat = 1080
        for rect in [CGRect(x: 100, y: 200, width: 400, height: 300),
                     CGRect(x: -1920, y: 0, width: 1920, height: 1200)] {   // secondary display
            let twice = Geometry.cocoaToAX(Geometry.cocoaToAX(rect, primaryHeight: h), primaryHeight: h)
            #expect(rectApprox(twice, rect))
        }
    }

    @Test func hudOriginCentersAboveBottom() {
        let visible = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let size = CGSize(width: 200, height: 40)
        let origin = Geometry.hudOrigin(size: size, visibleFrame: visible, bottomOffset: 120)
        #expect(approx(origin.x, visible.midX - size.width / 2))   // horizontally centered
        #expect(approx(origin.y, 120))                             // offset above the bottom edge
    }

    @Test func hudOriginRespectsSecondaryDisplayFrame() {
        // A secondary display whose visible frame doesn't start at the origin.
        let visible = CGRect(x: -1920, y: 300, width: 1920, height: 1200)
        let size = CGSize(width: 240, height: 44)
        let origin = Geometry.hudOrigin(size: size, visibleFrame: visible, bottomOffset: 100)
        #expect(approx(origin.x, visible.midX - size.width / 2))
        #expect(approx(origin.y, 400))                             // minY (300) + offset (100)
    }

    // MARK: Hiding windows

    private let laptop = CGRect(x: 0, y: 0, width: 1512, height: 982)
    private let size = CGSize(width: 800, height: 600)

    /// What macOS makes of it: the title bar stays above the bottom edge.
    private func landed(_ spot: CGPoint, on m: CGRect) -> CGRect {
        CGRect(x: spot.x, y: min(spot.y, m.maxY - 28), width: size.width, height: size.height)
    }

    @Test func hiddenWindowsLeaveOnlyAStrip() {
        let spot = Geometry.hidingSpot(for: size, home: laptop, monitors: [laptop])
        #expect(spot == CGPoint(x: 1511, y: 981))
        #expect(Geometry.isOutOfSight(landed(spot, on: laptop), monitors: [laptop]))
    }

    @Test func hiddenWindowsDoNotSpillOntoTheNextMonitor() {
        let left = CGRect(x: -1920, y: -100, width: 1920, height: 1080)
        let right = CGRect(x: 1512, y: -458, width: 2560, height: 1440)
        for monitors in [[laptop, right], [laptop, left], [laptop, left, right], [left, laptop, right]] {
            for home in monitors {
                let spot = Geometry.hidingSpot(for: size, home: home, monitors: monitors)
                let on = monitors.first { $0.maxY - 1 == spot.y } ?? home
                #expect(Geometry.isOutOfSight(landed(spot, on: on), monitors: monitors), "\(home) in \(monitors)")
            }
        }
    }

    /// A window that changes monitors also changes macOS desktops, so don't unless there's no other way.
    @Test func hiddenWindowsStayOnTheirMonitorIfOneCornerIsFree() {
        let right = CGRect(x: 1512, y: 0, width: 1920, height: 1080)
        #expect(Geometry.hidingSpot(for: size, home: laptop, monitors: [laptop, right]) == CGPoint(x: 1 - 800, y: 981))
        #expect(Geometry.hidingSpot(for: size, home: right, monitors: [laptop, right]) == CGPoint(x: 1512 + 1920 - 1, y: 1079))
    }

    @Test func aWindowIsOnlyOutOfSightWhenNobodyCouldClickIt() {
        #expect(Geometry.isOutOfSight(CGRect(x: 5000, y: 0, width: 100, height: 100), monitors: [laptop]))
        #expect(!Geometry.isOutOfSight(CGRect(x: 1500, y: 100, width: 800, height: 600), monitors: [laptop]))
        #expect(!Geometry.isOutOfSight(CGRect(x: 10, y: 10, width: 800, height: 600), monitors: [laptop]))
    }
}

import AppKit

struct ScreenInfo: Equatable {
    let displayID: DisplayID
    let frame: CGRect          // Cocoa coordinates
    let visibleFrame: CGRect   // Cocoa, excludes menu bar + Dock
    var uuid = ""              // the same monitor after a reconnect, when `displayID` may differ
}

/// Enumerates displays and converts their geometry into the AX coordinate space
/// the layout engine works in.
final class ScreenManager {
    private(set) var screens: [ScreenInfo] = []
    /// Height of the screen whose Cocoa origin is (0,0) — the Y-flip constant.
    private(set) var primaryHeight: CGFloat = 0
    private let read: () -> [ScreenInfo]
    private let isAsleep: (DisplayID) -> Bool
    private let isLocked: () -> Bool

    /// The arguments exist so tests can simulate monitors.
    init(read: @escaping () -> [ScreenInfo] = ScreenManager.connectedScreens,
         isAsleep: @escaping (DisplayID) -> Bool = { CGDisplayIsAsleep($0) != 0 },
         isLocked: @escaping () -> Bool = ScreenManager.sessionIsLocked) {
        self.read = read
        self.isAsleep = isAsleep
        self.isLocked = isLocked
        refresh()
    }

    static func connectedScreens() -> [ScreenInfo] {
        NSScreen.screens.map { s in
            let number = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            let uuid = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue()
            return ScreenInfo(displayID: number, frame: s.frame, visibleFrame: s.visibleFrame,
                              uuid: uuid.flatMap { CFUUIDCreateString(nil, $0) as String? } ?? "display-\(number)")
        }
    }

    func refresh() {
        screens = read()
        primaryHeight = screens.first?.frame.height ?? 0
    }

    var displayIDs: [DisplayID] { screens.map(\.displayID) }
    func screen(for id: DisplayID) -> ScreenInfo? { screens.first { $0.displayID == id } }

    /// True when a display is on and the user is logged in at it. With every display asleep,
    /// the screen locked, or another user switched in, AX liveness and CGS Space queries read
    /// garbage for windows that are perfectly fine — reconciliation must not trust them until
    /// this is true again.
    var isUsable: Bool {
        screens.contains { !isAsleep($0.displayID) } && !isLocked()
    }

    /// Reads the state instead of remembering lock and unlock notifications, which get lost.
    static func sessionIsLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        let locked = (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
        let present = (session["kCGSSessionOnConsoleKey"] as? NSNumber)?.boolValue ?? true
        return locked || !present
    }

    /// Tiling rectangle for a screen in AX coordinates, inset by the outer gap.
    func tilingAreaAX(for screen: ScreenInfo, outerGap: CGFloat) -> CGRect {
        let area = Geometry.cocoaToAX(screen.visibleFrame, primaryHeight: primaryHeight)
        // Insetting past the middle yields CGRect.null, whose origin is infinite. Leave at
        // least half the screen, and treat a negative gap as none.
        let gap = max(0, min(outerGap, min(area.width, area.height) / 4))
        return area.insetBy(dx: gap, dy: gap)
    }

    var framesAX: [CGRect] { screens.map { frameAX(of: $0) } }
    func frameAX(of screen: ScreenInfo) -> CGRect { Geometry.cocoaToAX(screen.frame, primaryHeight: primaryHeight) }

    /// The display whose AX frame contains the center of `axRect` (falls back to primary).
    func displayForAXRect(_ axRect: CGRect) -> DisplayID? {
        let center = CGPoint(x: axRect.midX, y: axRect.midY)
        for s in screens {
            if Geometry.cocoaToAX(s.frame, primaryHeight: primaryHeight).contains(center) {
                return s.displayID
            }
        }
        return screens.first?.displayID
    }
}

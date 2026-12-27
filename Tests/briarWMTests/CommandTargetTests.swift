import ApplicationServices
import Testing
@testable import briarWM

/// Which window a hotkey command acts on. Uses a made-up display and Space so the real
/// desktop never matches, and dummy AX elements that need no Accessibility permission.
@Suite struct CommandTargetTests {
    static let display: DisplayID = 999_001
    static let space: SpaceID = 999_001
    /// These tests make up macOS desktops by hand.
    private static let config: Config = {
        var config = Config()
        config.workspaces = "macos"
        return config
    }()

    /// One visible desktop holding two tiled windows, plus one visible floating window.
    private func makeManager() -> (wm: WindowManager, tree: BSPTree, tiled: [WinID], float: WinID) {
        let wm = WindowManager(config: Self.config)
        wm.frontmostPID = { nil }
        wm.activeSpace[Self.display] = Self.space
        let tree = wm.ensureTree(space: Self.space, display: Self.display)
        func dummy(_ pid: pid_t) -> WinID {
            wm.registry.register(AXWindow(element: AXUIElementCreateApplication(pid), pid: pid))
        }
        let tiled = [dummy(900_001), dummy(900_002)]
        tiled.forEach { tree.insert($0) }
        let float = dummy(900_003)
        wm.registry.setFloating(float, true)
        return (wm, tree, tiled, float)
    }

    @Test func tiledFocusIsTheTarget() {
        let (wm, _, tiled, _) = makeManager()
        wm.setFocused(tiled[0])
        #expect(wm.activeTarget()?.0 == tiled[0])
    }

    /// With a float focused, zoom / resize / send-to-desktop used to fall through to the
    /// desktop's last tiled window and act on that one instead.
    @Test func floatingFocusNeverFallsThroughToATiledWindow() {
        let (wm, _, _, float) = makeManager()
        wm.setFocused(float)
        #expect(wm.activeTarget() == nil)
        #expect(wm.focusedID == float)
    }

    /// Every reconcile pass used to move the cached focus off a float, so the next
    /// `toggle float` floated a tiled window instead of tiling the float back in.
    @Test func reconcileLeavesFocusOnAVisibleFloat() {
        let (wm, _, _, float) = makeManager()
        wm.setFocused(float)
        wm.repairFocusCache(moveFocus: false)
        #expect(wm.focusedID == float)
    }

    @Test func focusingAnotherTileEndsTheZoom() {
        let (wm, tree, tiled, float) = makeManager()
        wm.setFocused(tiled[0])
        tree.zoomed = tiled[0]
        wm.setFocused(float)                        // a float over a zoomed window is fine
        #expect(tree.zoomed == tiled[0])
        wm.setFocused(tiled[1])
        #expect(tree.zoomed == nil)
    }

    /// The menu-bar glyphs describe what's on screen, not a window left on another desktop.
    @Test func stickyStateFollowsTheVisibleDesktop() {
        let (wm, tree, tiled, float) = makeManager()
        wm.setFocused(tiled[0])
        tree.zoomed = tiled[0]
        #expect(wm.currentStickyState().zoomed)
        wm.activeSpace[Self.display] = Self.space + 1
        #expect(!wm.currentStickyState().zoomed)
        #expect(!wm.currentStickyState().focusedFloating)
        wm.setFocused(float)
        #expect(wm.currentStickyState().focusedFloating)
    }

    /// Two monitors: nothing on the second may send commands or focus to the first.
    private func makeTwoMonitors() -> (wm: WindowManager, left: [WinID], right: [WinID], rightTree: BSPTree) {
        let (wm, _, left, _) = makeManager()
        let display = Self.display + 1, space = Self.space + 1
        wm.activeSpace[display] = space
        let tree = wm.ensureTree(space: space, display: display)
        let right = [910_001, 910_002].map { (pid: pid_t) in
            wm.registry.register(AXWindow(element: AXUIElementCreateApplication(pid), pid: pid))
        }
        right.forEach { tree.insert($0) }
        return (wm, left, right, tree)
    }

    @Test func emptyDesktopKeepsFocusOnItsOwnMonitor() {
        let (wm, _, right, tree) = makeTwoMonitors()
        wm.setFocused(right[0])
        wm.activeSpace[tree.display] = 999_050          // switch to a desktop with no windows
        #expect(wm.activeTarget() == nil)
        wm.repairFocusCache(moveFocus: true)
        #expect(wm.focusedID == nil)
        #expect(wm.focusedDisplay() == tree.display)
    }

    @Test func nativeFullscreenHidesTheDesktopBehindIt() {
        let (wm, _, right, tree) = makeTwoMonitors()
        wm.setFocused(right[0])
        #expect(wm.activeTarget()?.0 == right[0])
        wm.fullscreenDisplays = [tree.display]
        #expect(wm.activeTarget() == nil)
        #expect(!wm.isActive(tree))
    }

    @Test func movingToAnotherMonitorLandsBesideTheNeighbour() {
        let (wm, left, right, tree) = makeTwoMonitors()
        tree.focused = right[1]
        // left[1] sits just left of right[0]; right[1] is further away.
        wm.desiredFrames = [left[0]: CGRect(x: 0, y: 0, width: 100, height: 100),
                            left[1]: CGRect(x: 100, y: 0, width: 100, height: 100),
                            right[0]: CGRect(x: 200, y: 0, width: 100, height: 100),
                            right[1]: CGRect(x: 300, y: 0, width: 100, height: 100)]
        wm.setFocused(left[1])
        wm.moveDirection(.right)
        #expect(tree.windowIDs == [right[0], left[1], right[1]])
        #expect(wm.focusedDisplay() == tree.display)
    }

    @Test func fallbackSpacesNeverMatchRealOnes() {
        let wm = WindowManager(config: Self.config)
        wm.frontmostPID = { nil }
        #expect(wm.pseudoSpace(3) != 3)
        #expect(wm.pseudoSpace(3) != wm.pseudoSpace(4))
    }

    @Test func leavingAModeNotifiesTheMenuBar() {
        let wm = WindowManager(config: Self.config)
        wm.frontmostPID = { nil }
        var shown: String? = "resize"
        wm.onModeChanged = { shown = $0 }
        wm.exitMode()
        #expect(shown == nil)
    }
}

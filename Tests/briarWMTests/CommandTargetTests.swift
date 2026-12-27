import ApplicationServices
import Testing
@testable import briarWM

/// Which window a hotkey command acts on. Uses a made-up display and Space so the real
/// desktop never matches, and dummy AX elements that need no Accessibility permission.
@Suite struct CommandTargetTests {
    static let display: DisplayID = 999_001
    static let space: SpaceID = 999_001

    /// One visible desktop holding two tiled windows, plus one visible floating window.
    private func makeManager() -> (wm: WindowManager, tree: BSPTree, tiled: [WinID], float: WinID) {
        let wm = WindowManager(config: Config())
        wm.activeSpace[Self.display] = Self.space
        // A dummy element has no frame or window-server id, so it resolves to the first real
        // display's pseudo-Space. Mark that as showing to make the float count as visible.
        let fallback = wm.screens.displayIDs.first ?? 0
        wm.activeSpace[fallback] = wm.pseudoSpace(fallback)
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
        let (wm, _, tiled, float) = makeManager()
        wm.setFocused(tiled[0])
        wm.zoomedID = tiled[0]
        wm.setFocused(float)                        // a float over a zoomed window is fine
        #expect(wm.zoomedID == tiled[0])
        wm.setFocused(tiled[1])
        #expect(wm.zoomedID == nil)
    }

    /// The menu-bar glyphs describe what's on screen, not a window left on another desktop.
    @Test func stickyStateFollowsTheVisibleDesktop() {
        let (wm, _, tiled, float) = makeManager()
        wm.setFocused(tiled[0])
        wm.zoomedID = tiled[0]
        #expect(wm.currentStickyState().zoomed)
        wm.activeSpace[Self.display] = Self.space + 1
        #expect(!wm.currentStickyState().zoomed)

        wm.setFocused(float)
        #expect(wm.currentStickyState().focusedFloating)
        wm.activeSpace[wm.screens.displayIDs.first ?? 0] = Self.space + 2
        #expect(!wm.currentStickyState().focusedFloating)
    }

    @Test func leavingAModeNotifiesTheMenuBar() {
        let wm = WindowManager(config: Config())
        var shown: String? = "resize"
        wm.onModeChanged = { shown = $0 }
        wm.exitMode()
        #expect(shown == nil)
    }
}

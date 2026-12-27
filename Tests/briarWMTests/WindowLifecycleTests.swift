import CoreGraphics
import Testing
@testable import briarWM

/// Whole-manager scenarios on a simulated Mac: windows come and go, and the layout and the
/// keyboard focus have to end up where a person would expect.
@Suite struct WindowLifecycleTests {

    private func id(_ w: FakeMac.Window, _ wm: WindowManager) -> WinID? { wm.registry.id(for: w.element) }

    /// Three windows on one monitor, tiled with no overlap. The layout most tests start from.
    private func three(_ mac: FakeMac, _ wm: WindowManager) -> [FakeMac.Window] { (0..<3).map { _ in mac.openApp(wm) } }

    private func expectTiled(_ mac: FakeMac, _ wm: WindowManager, _ windows: [FakeMac.Window], monitor: Int = 0,
                             _ note: Comment? = nil, at place: SourceLocation = #_sourceLocation) {
        var frames: [WinID: CGRect] = [:]
        for (i, w) in windows.enumerated() { frames[WinID(UInt(i + 1))] = w.frame }
        #expect(layoutProblems(frames, area: mac.tilingArea(wm, monitor), gap: wm.config.gaps.inner) == [], note, sourceLocation: place)
    }

    @Test func openedWindowsFillTheScreen() {
        FakeMac.run { mac, wm in
            let w = three(mac, wm)
            expectTiled(mac, wm, w)
            #expect(wm.focusedID == id(w[2], wm))
        }
    }

    // MARK: Windows out of sight

    @Test func minimizedWindowReturnsToItsPlace() {
        FakeMac.run { mac, wm in
            let w = three(mac, wm)
            let before = w.map(\.frame)
            mac.minimize(w[0], wm)
            expectTiled(mac, wm, [w[1], w[2]])
            mac.click(w[2], wm)
            mac.unminimize(w[0], wm)
            #expect(w.map(\.frame) == before)
            #expect(wm.focusedID == id(w[0], wm))
        }
    }

    @Test func nativeFullscreenKeepsTheSlot() {
        FakeMac.run { mac, wm in
            let w = three(mac, wm)
            let before = w.map(\.frame)
            let desktops = wm.trees.count
            mac.enterFullscreen(w[1], wm)
            #expect(wm.trees.count == desktops, "the fullscreen desktop must not get a tree")
            #expect(wm.activeTarget() == nil, "the desktop behind must not take commands")
            mac.leaveFullscreen(w[1], wm)
            #expect(w.map(\.frame) == before)
        }
    }

    @Test func hidingAnAppClosesItsGapsAndShowingItRestoresThem() {
        FakeMac.run { mac, wm in
            let app = mac.launch(wm)
            let a = mac.open(app, wm), other = mac.openApp(wm), b = mac.open(app, wm)
            let before = [a, other, b].map(\.frame)
            app.hidden = true
            wm.appHidden(pid: app.pid)
            mac.pump(wm)
            expectTiled(mac, wm, [other])
            app.hidden = false
            wm.appShown(pid: app.pid)
            mac.pump(wm)
            #expect([a, other, b].map(\.frame) == before)
        }
    }

    /// The un-minimize notification can go missing. The next reconcile has to notice.
    @Test func missedUnminimizeIsRepaired() {
        FakeMac.run { mac, wm in
            let w = three(mac, wm)
            let before = w.map(\.frame)
            mac.minimize(w[1], wm)
            w[1].minimized = false
            wm.reconcileSpaces()
            mac.pump(wm)
            #expect(w.map(\.frame) == before)
        }
    }

    // MARK: Focus follows

    @Test func closingTheFocusedWindowFocusesItsNeighbour() {
        FakeMac.run { mac, wm in
            let w = three(mac, wm)
            mac.close(w[2], wm)
            #expect(mac.frontmost === w[1].app, "the keyboard was left with the app that has no window")
            #expect(wm.focusedID == id(w[1], wm))
            mac.quit(w[1].app, wm)
            #expect(mac.frontmost === w[0].app)
            mac.minimize(w[0], wm)
            #expect(wm.focusedID == nil)
        }
    }

    @Test func closingABackgroundWindowLeavesFocusAlone() {
        FakeMac.run { mac, wm in
            let w = three(mac, wm)
            mac.click(w[0], wm)
            mac.close(w[2], wm)
            #expect(mac.frontmost === w[0].app)
            #expect(wm.focusedID == id(w[0], wm))
        }
    }

    @Test func backgroundAppsDoNotTakeTheFocus() {
        FakeMac.run { mac, wm in
            let w = three(mac, wm)
            mac.click(w[0], wm)
            wm.focusChanged(pid: w[2].app.pid)                      // it isn't in front
            #expect(wm.focusedID == id(w[0], wm))
            let opened = mac.open(w[1].app, wm, front: false)
            #expect(wm.focusedID == id(w[0], wm))
            #expect(wm.trees.values.first { $0.contains(id(w[0], wm)!) }?.focused == id(w[0], wm))
            expectTiled(mac, wm, w + [opened])
        }
    }

    /// Two keys in a row: macOS still names the old window when the second one arrives.
    @Test func quickKeysActOnTheWindowJustFocused() {
        FakeMac.run { mac, wm in
            let w = three(mac, wm)
            wm.focusDirection(.left)
            #expect(wm.focusedID == id(w[0], wm))
            mac.frontmost = w[2].app                                // not caught up yet
            #expect(wm.activeTarget()?.0 == id(w[0], wm))
        }
    }

    // MARK: Dialogs

    @Test func commandsIgnoreTheTileBehindADialog() {
        FakeMac.run { mac, wm in
            let w = three(mac, wm)
            let before = w.map(\.frame)
            let dialog = mac.open(w[1].app, wm) { $0.resizable = false; $0.subrole = "AXDialog" }
            wm.toggleFullscreen()
            wm.moveDirection(.left)
            wm.toggleFloatFocused()
            wm.balanceFocusedDisplay()
            #expect(w.map(\.frame) == before)
            wm.closeFocused()
            mac.pump(wm)
            #expect(dialog.closed && !w.contains { $0.closed }, "close must hit the dialog, not a tile")
        }
    }

    // MARK: Zoom

    @Test func eachMonitorHasItsOwnZoom() {
        FakeMac.run(monitors: 2) { mac, wm in
            let left = [mac.openApp(wm), mac.openApp(wm)]
            mac.clickWallpaper(1, wm)                               // the next windows open there
            let right = [mac.openApp(wm), mac.openApp(wm)]
            mac.click(left[0], wm); wm.toggleFullscreen(); mac.pump(wm)
            mac.click(right[0], wm); wm.toggleFullscreen(); mac.pump(wm)
            #expect(left[0].frame == mac.tilingArea(wm, 0))
            #expect(right[0].frame == mac.tilingArea(wm, 1))
            mac.click(left[0], wm); wm.toggleFullscreen(); mac.pump(wm)
            expectTiled(mac, wm, left)
            #expect(right[0].frame == mac.tilingArea(wm, 1), "un-zooming one monitor un-zoomed the other")
        }
    }

    // MARK: Empty monitors

    @Test func windowsAndFocusCanGoToAnEmptyMonitor() {
        FakeMac.run(monitors: 2) { mac, wm in
            let w = [mac.openApp(wm), mac.openApp(wm)]
            wm.moveDirection(.right)
            mac.pump(wm)
            #expect(w[1].frame == mac.tilingArea(wm, 1))
            expectTiled(mac, wm, [w[0]])
            mac.close(w[1], wm)

            mac.click(w[0], wm)
            wm.focusDirection(.right)
            #expect(wm.focusedID == nil && mac.nothingFocused, "keys must not go to the window left behind")
            #expect(wm.focusedDisplay() == mac.monitors[1].id)
            // macOS may open the next window anywhere. It belongs where the user is.
            let next = mac.openApp(wm, on: 0)
            #expect(next.frame == mac.tilingArea(wm, 1))
            wm.focusDirection(.left)
            #expect(wm.focusedID == id(w[0], wm))
        }
    }

    // MARK: Floating

    @Test func workspaceFloatSurvivesMinimizingAndManualTiling() {
        FakeMac.run { mac, wm in
            let w = three(mac, wm)
            let before = w.map(\.frame)
            wm.toggleWorkspaceFloat()
            mac.minimize(w[1], wm)
            mac.click(w[0], wm)
            wm.toggleFloatFocused()                                 // tile just this one
            wm.toggleWorkspaceFloat()
            mac.pump(wm)
            expectTiled(mac, wm, [w[0], w[2]])
            mac.unminimize(w[1], wm)
            #expect(w.map(\.frame) == before)
        }
    }

    @Test func tabsOfAFloatingWindowStayFloating() {
        FakeMac.run { mac, wm in
            let app = mac.launch(wm)
            let first = mac.open(app, wm), tile = mac.openApp(wm)
            mac.click(first, wm)
            wm.toggleFloatFocused()
            first.frame = CGRect(x: 300, y: 300, width: 500, height: 400)
            wm.windowMovedOrResized(first.element, pid: app.pid)
            let float = id(first, wm)!
            // Cmd+T: the new tab covers the old one, which leaves the screen.
            first.space = 0
            let tab = mac.open(app, wm, frame: first.frame)
            #expect(id(tab, wm) == float && wm.registry.isFloating(float))
            expectTiled(mac, wm, [tile])
            // Close it: the first tab comes back as the same floating window.
            first.space = tile.space
            mac.close(tab, wm)
            wm.focusChanged(pid: app.pid)
            #expect(id(first, wm) == float && wm.registry.isFloating(float))
            expectTiled(mac, wm, [tile])
        }
    }

    @Test func closedFloatsAreForgottenEvenWithoutANotification() {
        FakeMac.run { mac, wm in
            let w = three(mac, wm)
            wm.toggleFloatFocused()
            let float = id(w[2], wm)!
            w[2].closed = true
            w[2].app.windows = []
            wm.reconcileSpaces()
            #expect(wm.registry.window(for: float) == nil)
        }
    }

    // MARK: Monitors

    @Test func unpluggedMonitorGetsItsLayoutBack() {
        FakeMac.run(monitors: 2) { mac, wm in
            let left = mac.openApp(wm)
            mac.clickWallpaper(1, wm)
            let right = [mac.openApp(wm), mac.openApp(wm)]
            expectTiled(mac, wm, right, monitor: 1)
            let before = right.map(\.frame)
            let homes = right.map(\.space)
            let monitor = mac.unplug(1)
            mac.announceDisplayChange(wm)
            // Our own workspace moves along to the monitor that is left. A macOS desktop is
            // gone, so its windows wait where macOS put them.
            expectTiled(mac, wm, wm.ownWorkspaces ? right : [left])
            #expect(mac.isSeen(left) != wm.ownWorkspaces)
            mac.plug(monitor)
            for (w, home) in zip(right, homes) { w.space = home }   // macOS puts them back
            mac.announceDisplayChange(wm)
            #expect(right.map(\.frame) == before)
            expectTiled(mac, wm, [left])
        }
    }

    /// Quitting must not leave anything of the app behind, whatever state its windows were in.
    @Test func quittingForgetsEveryWindow() {
        FakeMac.run { mac, wm in
            let app = mac.launch(wm)
            let w = (0..<4).map { _ in mac.open(app, wm) }
            let other = mac.openApp(wm)
            mac.minimize(w[0], wm)
            mac.click(w[1], wm); wm.toggleFloatFocused()
            mac.enterFullscreen(w[2], wm)
            mac.quit(app, wm)
            #expect(wm.registry.allIDs == [id(other, wm)])
            #expect(wm.registry.away.isEmpty && wm.registry.floating.isEmpty)
        }
    }

    @Test func restartKeepsTheLayoutAndTheFloats() {
        FakeMac.run { mac, wm in
            let w = three(mac, wm) + [mac.openApp(wm)]
            wm.resizeFocused(.left, 120)
            wm.toggleFloatFocused()                                 // the last one floats
            mac.click(w[1], wm)
            wm.toggleSplit()
            mac.pump(wm)
            w[3].frame = CGRect(x: 300, y: 300, width: 500, height: 400)
            let before = w.map(\.frame)
            let next = mac.restart(wm)
            #expect(w.map(\.frame) == before)
            #expect(next.registry.isFloating(next.registry.id(for: w[3].element)!))
        }
    }

    /// A reconnect is a burst of notifications while macOS shuffles windows. Reacting to each
    /// one is what made windows bounce from screen to screen.
    @Test func nothingMovesUntilTheDisplaysAreQuiet() {
        FakeMac.run(monitors: 2) { mac, wm in
            let left = [mac.openApp(wm), mac.openApp(wm)]
            mac.clickWallpaper(1, wm)
            let right = mac.openApp(wm)
            wm.settleSoon("test")                                   // "about to change"
            let writes = mac.frameWrites
            _ = mac.unplug(1)
            mac.pump(wm)
            for _ in 0..<5 {
                mac.advance(0.5, wm)
                wm.settleSoon("test")
                wm.reconcileSpaces()
                wm.pollReconcile()
                wm.resizeFocused(.left, 40)   // keys still work, and wait
                mac.pump(wm)
            }
            #expect(mac.frameWrites == writes)
            mac.advance(1, wm)
            expectTiled(mac, wm, wm.ownWorkspaces ? [right] : left)
            #expect(right.frame.minX < 1600)
        }
    }

    @Test func aDisplayThatNeverGoesQuietIsHandledAnyway() {
        FakeMac.run(monitors: 2) { mac, wm in
            let w = [mac.openApp(wm), mac.openApp(wm)]
            mac.monitors[0].frame.size.width = 1200                 // resolution change
            for _ in 0..<20 { wm.settleSoon("test"); mac.advance(0.4, wm) }
            #expect(w.allSatisfy { $0.frame.maxX <= 1200 })         // well before it goes quiet
            expectTiled(mac, wm, w)
        }
    }

    /// While locked, macOS reports nonsense about every window. The display is on, so checking
    /// only for sleep is not enough.
    @Test func lockingTheScreenFreezesTheLayout() {
        FakeMac.run { mac, wm in
            let w = three(mac, wm)
            let before = w.map(\.frame)
            let saved = w.map(\.app.windows)
            mac.locked = true
            wm.displaysWillSleep()
            for x in w { x.app.windows = [] }                       // every window reads as gone
            wm.reconcileSpaces(); wm.pollReconcile(); mac.advance(30, wm); wm.pollReconcile()
            #expect(wm.registry.allIDs.count == 3)
            // Only one reading as gone looks just like a closed window.
            for (x, list) in zip(w, saved).dropFirst() { x.app.windows = list }
            wm.pollReconcile(); mac.advance(2, wm); wm.reconcileSpaces()
            #expect(wm.registry.allIDs.count == 3)
            for (x, list) in zip(w, saved) { x.app.windows = list }
            mac.locked = false
            wm.pollReconcile()                                      // the unlock notification got lost
            mac.advance(2, wm)
            #expect(w.map(\.frame) == before)
            mac.close(w[0], wm)
            expectTiled(mac, wm, [w[1], w[2]])
        }
    }

    // MARK: Work per event

    @Test func switchingAppsDoesNotAskEveryOtherApp() {
        func cost(apps: Int) -> Int {
            var reads = 0
            FakeMac.run { mac, wm in
                let w = (0..<apps).map { _ in mac.openApp(wm) }
                mac.bringToFront(w[0])
                mac.axReads = 0
                wm.appCameToFront(pid: w[0].app.pid, isRegular: true)
                mac.pump(wm)
                reads = mac.axReads
            }
            return reads
        }
        #expect(cost(apps: 12) <= cost(apps: 3) + 2, "\(cost(apps: 3)) reads with 3 apps, \(cost(apps: 12)) with 12")
    }

    /// Some apps refuse to get smaller than a certain size.
    @Test func aWindowThatRefusesItsSizeIsNotAskedForever() {
        FakeMac.run { mac, wm in
            let app = mac.launch(wm)
            let stubborn = mac.open(app, wm) { $0.minSize = CGSize(width: 1000, height: 700) }
            _ = [mac.openApp(wm), mac.openApp(wm)]
            for _ in 0..<3 { wm.reconcileSpaces(); mac.pump(wm) }
            let writes = mac.frameWrites
            for _ in 0..<5 { wm.reconcileSpaces(); mac.pump(wm) }
            #expect(mac.frameWrites == writes)
            // Dragging it away still snaps it back.
            let home = stubborn.frame.origin
            stubborn.frame.origin = CGPoint(x: 400, y: 300)
            wm.windowMovedOrResized(stubborn.element, pid: app.pid)
            mac.pump(wm)
            #expect(stubborn.frame.origin == home)
        }
    }
}

import CoreGraphics
import Foundation
import Testing
@testable import briarWM

/// briarWM's own workspaces on a simulated Mac: which windows are in view, and who has the keyboard.
@Suite struct WorkspaceTests {

    private func id(_ w: FakeMac.Window, _ wm: WindowManager) -> WinID? { wm.registry.id(for: w.element) }

    private func run(monitors: Int = 1, config: Config = Config(), _ body: (FakeMac, WindowManager) throws -> Void) rethrows {
        try FakeMac.run(monitors: monitors, config: config, only: .own, body)
    }

    /// The number of the workspace each monitor shows, left to right.
    private func shown(_ mac: FakeMac, _ wm: WindowManager) -> [Int?] {
        mac.monitors.map { wm.activeSpace[$0.id].flatMap(WindowManager.workspaceNumber) }
    }

    private func seen(_ mac: FakeMac, _ windows: [FakeMac.Window]) -> [Bool] { windows.map(mac.isSeen) }

    /// Click the desktop of the second monitor and open a window there.
    private func openOnTheRight(_ mac: FakeMac, _ wm: WindowManager) -> FakeMac.Window {
        mac.clickWallpaper(1, wm)
        return mac.openApp(wm, on: 1)
    }

    private func openDialog(_ mac: FakeMac, _ wm: WindowManager, on monitor: Int = 0) -> FakeMac.Window {
        mac.open(mac.launch(wm), wm, on: monitor) { $0.subrole = "AXDialog"; $0.resizable = false }
    }

    // MARK: Switching

    @Test func switchingHidesOneWorkspaceAndShowsAnother() {
        run { mac, wm in
            let first = [mac.openApp(wm), mac.openApp(wm)]
            let before = first.map(\.frame)
            wm.switchToDesktop(2)
            mac.pump(wm)
            #expect(shown(mac, wm) == [2])
            #expect(seen(mac, first) == [false, false])
            #expect(mac.keyWindow == nil, "what you type must not go to a hidden window")

            let second = mac.openApp(wm)
            #expect(rectsApproxEqual(second.frame, mac.tilingArea(wm)), "it has the workspace to itself")
            wm.switchToDesktop(1)
            mac.pump(wm)
            #expect(first.map(\.frame) == before)
            #expect(!mac.isSeen(second))
            #expect(mac.keyWindow === first[1], "the one used last")
        }
    }

    @Test func hiddenWindowsLeaveNoTraceInTheLayout() {
        run { mac, wm in
            let w = mac.openApp(wm)
            wm.switchToDesktop(2)
            mac.pump(wm)
            let writes = mac.frameWrites
            wm.reconcileSpaces()
            mac.pump(wm)
            mac.advance(5, wm)
            #expect(mac.frameWrites == writes, "a hidden window must be left alone")
            #expect(wm.treeContaining(id(w, wm)!)?.windowIDs == [id(w, wm)!])
        }
    }

    @Test func backAndForthAndNextFollowTheWorkspacesInUse() {
        run { mac, wm in
            for n in [1, 3, 5] {
                wm.switchToDesktop(n)
                _ = mac.openApp(wm)
            }
            wm.switchToDesktopBack()
            #expect(shown(mac, wm) == [3])
            wm.switchToDesktopBack()
            #expect(shown(mac, wm) == [5])
            wm.switchToDesktopRelative(1)
            #expect(shown(mac, wm) == [1], "after the last comes the first")
            wm.switchToDesktopRelative(1)
            #expect(shown(mac, wm) == [3])
        }
    }

    @Test func anEmptyWorkspaceIsAnnouncedAndThenForgotten() {
        run { mac, wm in
            _ = mac.openApp(wm)
            var events: [HudEvent] = []
            wm.onHudEvent = { event, _ in events.append(event) }
            var numbers: [Int?] = []
            wm.onWorkspaceChanged = { numbers.append($0) }
            wm.switchToDesktop(4)
            #expect(events == [.emptyWorkspace(4)])
            #expect(wm.workspaceList().map(\.number) == [1, 4])
            wm.switchToDesktop(1)
            #expect(events.count == 1, "you can see that one")
            #expect(wm.workspaceList().map(\.number) == [1])
            #expect(numbers == [4, 1])
        }
    }

    // MARK: Moving windows

    @Test func movingATileSendsItAwayAndClosesTheGap() {
        run { mac, wm in
            let w = [mac.openApp(wm), mac.openApp(wm)]
            wm.moveFocusedToDesktop(2)
            mac.pump(wm)
            #expect(shown(mac, wm) == [1])
            #expect(seen(mac, w) == [true, false])
            #expect(rectsApproxEqual(w[0].frame, mac.tilingArea(wm)))
            #expect(mac.keyWindow === w[0])
            wm.switchToDesktop(2)
            mac.pump(wm)
            #expect(seen(mac, w) == [false, true])
            #expect(rectsApproxEqual(w[1].frame, mac.tilingArea(wm)))
        }
    }

    @Test func movingCanTakeYouAlong() {
        var config = Config()
        config.layout.moveFollowsFocus = true
        run(config: config) { mac, wm in
            let w = [mac.openApp(wm), mac.openApp(wm)]
            wm.moveFocusedToDesktop(2)
            mac.pump(wm)
            #expect(shown(mac, wm) == [2])
            #expect(seen(mac, w) == [false, true])
            #expect(mac.keyWindow === w[1])
        }
    }

    @Test func aFloatingWindowComesBackWhereItWas() {
        run { mac, wm in
            let w = mac.openApp(wm)
            wm.toggleFloatFocused()
            mac.pump(wm)
            w.frame = CGRect(x: 310, y: 220, width: 640, height: 480)
            wm.moveFocusedToDesktop(2)
            mac.pump(wm)
            #expect(!mac.isSeen(w))
            wm.switchToDesktop(2)
            mac.pump(wm)
            #expect(w.frame == CGRect(x: 310, y: 220, width: 640, height: 480))
            #expect(mac.keyWindow === w)
        }
    }

    @Test func dialogsBelongToTheWorkspaceTheyOpenedOn() {
        run { mac, wm in
            _ = mac.openApp(wm)
            let dialog = openDialog(mac, wm)
            let place = dialog.frame
            wm.switchToDesktop(2)
            mac.pump(wm)
            #expect(!mac.isSeen(dialog))
            wm.switchToDesktop(1)
            mac.pump(wm)
            #expect(dialog.frame == place)
        }
    }

    // MARK: More than one monitor

    @Test func aWorkspaceOpensOnTheMonitorItLivesOn() {
        run(monitors: 2) { mac, wm in
            let left = mac.openApp(wm), right = openOnTheRight(mac, wm)
            #expect(shown(mac, wm) == [1, 2])
            mac.click(left, wm)
            wm.switchToDesktop(2)
            mac.pump(wm)
            #expect(shown(mac, wm) == [1, 2], "it's already in view, only the keyboard goes there")
            #expect(mac.keyWindow === right)
            #expect(seen(mac, [left, right]) == [true, true])
        }
    }

    @Test func movingToAWorkspaceInViewCarriesTheWindowThere() {
        run(monitors: 2) { mac, wm in
            let w = [mac.openApp(wm), mac.openApp(wm)]
            let dialog = openDialog(mac, wm)
            wm.moveFocusedToDesktop(2)
            mac.click(w[1], wm)
            wm.moveFocusedToDesktop(2)
            mac.pump(wm)
            #expect(rectsApproxEqual(w[1].frame, mac.tilingArea(wm, 1)))
            #expect(wm.screens.displayForAXRect(dialog.frame) == mac.monitors[1].id)
            #expect(seen(mac, [w[0], w[1], dialog]) == [true, true, true])
        }
    }

    @Test func aWholeWorkspaceCanMoveToAnotherMonitor() {
        run(monitors: 2) { mac, wm in
            let w = [mac.openApp(wm), mac.openApp(wm), openDialog(mac, wm)]
            let other = openOnTheRight(mac, wm)
            mac.click(w[0], wm)
            wm.moveWorkspaceToMonitor(.right)
            mac.pump(wm)
            #expect(shown(mac, wm)[1] == 1)
            #expect(seen(mac, w) == [true, true, true])
            #expect(w.allSatisfy { wm.screens.displayForAXRect($0.frame) == mac.monitors[1].id })
            #expect(!mac.isSeen(other), "the one it covers waits")
            #expect(mac.keyWindow === w[0])
        }
    }

    /// Whether a window there has the keyboard or not.
    @Test(arguments: [true, false]) func undockingKeepsTheWorkspaceInUseAndDockingPutsItBack(typing: Bool) {
        run(monitors: 2) { mac, wm in
            let home = mac.openApp(wm)
            let w = [openOnTheRight(mac, wm), openOnTheRight(mac, wm)]
            let before = w.map(\.frame)
            if !typing { mac.clickWallpaper(1, wm) }
            let monitor = mac.unplug(1)
            mac.announceDisplayChange(wm)
            #expect(shown(mac, wm) == [2], "you were working on it")
            #expect(seen(mac, [home] + w) == [false, true, true])
            wm.switchToDesktop(1)
            mac.pump(wm)
            #expect(seen(mac, [home] + w) == [true, false, false])
            #expect(mac.keyWindow === home)

            mac.plug(monitor)
            mac.announceDisplayChange(wm)
            #expect(shown(mac, wm) == [1, 2])
            #expect(w.map(\.frame) == before)
            #expect(mac.isSeen(home))
        }
    }

    @Test func aNewWindowJoinsAWorkspaceThatFloats() {
        run(monitors: 2) { mac, wm in
            let w = openOnTheRight(mac, wm)
            wm.toggleWorkspaceFloat()
            mac.pump(wm)
            // It opens on the left monitor while you're working on the right one.
            let fresh = mac.open(mac.launch(wm), wm, frame: CGRect(x: 100, y: 100, width: 500, height: 400), front: true)
            #expect(wm.treeHolding(id(fresh, wm)!) == nil || !wm.registry.isFloating(id(fresh, wm)!), "tiled or floating, not both")
            #expect(wm.homeWorkspace(of: id(fresh, wm)!) == wm.homeWorkspace(of: id(w, wm)!))
            #expect(wm.registry.isFloating(id(fresh, wm)!))
            #expect(wm.screens.displayForAXRect(fresh.frame) == mac.monitors[1].id)
        }
    }

    // MARK: Focus from outside

    @Test func switchingAppsGoesToTheirWorkspace() {
        run { mac, wm in
            let first = mac.openApp(wm)
            wm.switchToDesktop(2)
            let second = mac.openApp(wm)
            mac.click(first, wm)            // Cmd+Tab
            mac.advance(1, wm)
            #expect(shown(mac, wm) == [1])
            #expect(seen(mac, [first, second]) == [true, false])
            #expect(mac.keyWindow === first)
        }
    }

    /// macOS gives the keyboard to another window of the app when one closes, hidden or not.
    @Test func closingAWindowDoesNotTakeYouElsewhere() {
        run { mac, wm in
            let app = mac.launch(wm)
            let away = mac.open(app, wm)
            wm.switchToDesktop(2)
            let stays = mac.openApp(wm)
            let closes = mac.open(app, wm)
            mac.close(closes, wm)
            mac.advance(1, wm)
            #expect(shown(mac, wm) == [2])
            #expect(!mac.isSeen(away))
            #expect(mac.keyWindow === stays)
        }
    }

    /// The same, when macOS says where the keyboard went before it says that a window is gone.
    @Test func aLateCloseNotificationDoesNotTakeYouElsewhere() {
        run { mac, wm in
            let app = mac.launch(wm)
            let away = mac.open(app, wm)
            wm.switchToDesktop(2)
            let stays = mac.openApp(wm)
            let closes = mac.open(app, wm)
            closes.closed = true
            app.windows.removeAll { $0 === closes }
            app.focused = away
            wm.focusChanged(pid: app.pid)
            mac.advance(1, wm)
            #expect(shown(mac, wm) == [2])
            #expect(mac.keyWindow === stays)
            wm.windowDestroyed(closes.element, pid: app.pid)
            mac.pump(wm)
            #expect(shown(mac, wm) == [2])
            #expect(rectsApproxEqual(stays.frame, mac.tilingArea(wm)))
        }
    }

    // MARK: Fullscreen

    @Test func switchingLeavesAFullscreenWindow() {
        run { mac, wm in
            let w = [mac.openApp(wm), mac.openApp(wm)]
            mac.enterFullscreen(w[1], wm)
            wm.switchToDesktop(2)
            mac.pump(wm)
            #expect(mac.monitors[0].current == mac.monitors[0].desktop, "the fullscreen window would cover it")
            #expect(shown(mac, wm) == [2])
            #expect(!mac.isSeen(w[0]))
        }
    }

    // MARK: Quitting

    @Test func quittingPutsEveryWindowBackInView() {
        run(monitors: 2) { mac, wm in
            let tile = mac.openApp(wm), dialog = openDialog(mac, wm), docked = mac.openApp(wm)
            mac.minimize(docked, wm)
            for n in [3, 4] {
                wm.switchToDesktop(n)
                _ = mac.openApp(wm)
            }
            #expect(seen(mac, [tile, dialog]) == [false, false])
            wm.showAllWindows()
            docked.minimized = false
            #expect(mac.windows.allSatisfy(mac.isSeen))
        }
    }

    /// A window put on a monitor that shows a fullscreen window would join that one's desktop.
    @Test func quittingKeepsWindowsOffAFullscreenDesktop() {
        run(monitors: 2) { mac, wm in
            _ = mac.openApp(wm)
            let w = mac.openApp(wm)
            let video = openOnTheRight(mac, wm)
            mac.enterFullscreen(video, wm)
            mac.click(w, wm)
            wm.moveFocusedToDesktop(2)
            mac.pump(wm)
            #expect(!mac.isSeen(w))
            wm.showAllWindows()
            #expect(mac.isSeen(w))
            #expect(w.space == mac.monitors[0].desktop)
        }
    }

    @Test(arguments: [false, true]) func workspacesSurviveARestart(crashed: Bool) {
        run(monitors: 2) { mac, first in
            let a = [mac.openApp(first), mac.openApp(first)]
            let dialog = openDialog(mac, first)
            first.switchToDesktop(3)
            let b = mac.openApp(first)
            let right = openOnTheRight(mac, first)
            mac.click(b, first)
            first.switchToDesktop(1)
            mac.pump(first)
            let frames = (a + [dialog, right]).map(\.frame)
            first.switchToDesktop(3)
            mac.pump(first)

            let wm = mac.restart(first, crashed: crashed)
            #expect(shown(mac, wm) == [3, 2])
            #expect(seen(mac, a + [dialog, b, right]) == [false, false, false, true, true])
            wm.switchToDesktop(1)
            mac.pump(wm)
            #expect((a + [dialog, right]).map(\.frame) == frames)
            #expect(!mac.isSeen(b))
        }
    }

    // MARK: The menu

    @Test func menuTitlesStayShort() {
        func title(_ apps: [String]) -> String { WorkspaceEntry(number: 3, showing: true, apps: apps).title }
        #expect(title([]) == "3: empty")
        #expect(title(["Mail", "Safari"]) == "3: Mail, Safari")
        #expect(title(["A", "B", "C", "D"]) == "3: A, B, C, D")
        #expect(title(["A", "B", "C", "D", "E"]) == "3: A, B, C and 2 more")
    }
}

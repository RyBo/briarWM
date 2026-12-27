import CoreGraphics
import Testing
@testable import briarWM

/// Random sequences of things users, apps and macOS do, on a simulated Mac. After every step
/// the screen has to make sense, whatever happened before.
@Suite struct ManagerFuzzTests {

    /// Everything that must hold between any two events.
    static func problems(_ mac: FakeMac, _ wm: WindowManager) -> [String] {
        var out: [String] = []
        for tree in wm.allTrees { out += structuralProblems(tree) }

        let open = Set(mac.windows.compactMap { wm.registry.id(for: $0.element) })
        for id in wm.registry.allIDs where !open.contains(id) { out.append("\(id) is closed but still registered") }

        for w in mac.windows {
            guard let id = wm.registry.id(for: w.element) else {
                if mac.isOnScreen(w), w.resizable, !w.fullscreen { out.append("window \(w.id) is not managed") }
                continue
            }
            let homes = wm.allTrees.filter { $0.contains(id) }.count
            let expected = wm.registry.isFloating(id) || wm.registry.isAway(id) ? 0 : 1
            if homes != expected { out.append("\(id) is in \(homes) trees, expected \(expected)") }
            // Hidden windows can wait on another monitor, whose desktops don't matter then.
            let home = wm.homeWorkspace(of: id).flatMap { wm.trees[$0]?.display }
            let parked = wm.ws.hidden[id] != nil && mac.monitors.contains { $0.id != home && $0.spaces.contains { $0.id == w.space } }
            let elsewhere = wm.ownWorkspaces && !parked && !mac.monitors.contains { $0.desktop == w.space }
            let outOfSight = w.minimized || w.app.hidden || w.fullscreen || elsewhere
            if outOfSight != wm.registry.isAway(id) { out.append("\(id) away=\(!outOfSight) but it is \(outOfSight ? "out of" : "in") sight") }
        }

        if wm.ownWorkspaces { out += workspaceProblems(mac, wm) }

        for (i, m) in mac.monitors.enumerated() {
            guard let space = wm.activeSpace[m.id], let tree = wm.trees[space], wm.isActive(tree) else { continue }
            var frames: [WinID: CGRect] = [:]
            for id in tree.windowIDs where id != tree.zoomed {
                guard let w = mac.windows.first(where: { wm.registry.id(for: $0.element) == id }) else { continue }
                if !mac.isOnScreen(w) { out.append("\(id) holds a tile but is not on screen") }
                guard let want = wm.desiredFrames[id] else { out.append("\(id) has no computed frame"); continue }
                // Windows a hair off are left alone on purpose, so compare with the same slack.
                // A window with a minimum size takes up more room than its tile.
                // Its title bar can't go below the bottom edge either.
                let lowest = mac.lowestTitleBar(i)
                let real = CGRect(origin: CGPoint(x: want.minX, y: min(want.minY, lowest)), size: CGSize(width: max(want.width, w.minSize.width),
                                                                    height: max(want.height, w.minSize.height)))
                if !rectsApproxEqual(w.frame, real) { out.append("\(id) is at \(w.frame), should be \(want)") }
                frames[id] = want
            }
            if let z = tree.zoomed {
                let w = mac.windows.first { wm.registry.id(for: $0.element) == z }
                if !rectsApproxEqual(w?.frame ?? .zero, mac.tilingArea(wm, i).union(CGRect(origin: mac.tilingArea(wm, i).origin, size: w?.minSize ?? .zero))) { out.append("zoomed \(z) does not fill the screen") }
            } else {
                out += layoutProblems(frames, area: mac.tilingArea(wm, i), gap: wm.config.gaps.inner)
                    .map { "monitor \(i): \($0)" }
            }
        }

        if let f = wm.focusedID {
            let tiled = wm.treeContaining(f).map(wm.isActive) ?? false
            if !tiled && !wm.isVisibleFloat(f) && !mac.monitors.contains(where: { $0.spaces.contains { $0.type != 0 } }) {
                out.append("focus is on \(f), which is not on screen")
            }
        }
        return out
    }

    /// What has to hold for briarWM's own workspaces.
    static func workspaceProblems(_ mac: FakeMac, _ wm: WindowManager) -> [String] {
        var out: [String] = []
        for m in mac.monitors {
            guard let space = wm.activeSpace[m.id], let tree = wm.trees[space] else { out.append("\(m.uuid) shows no workspace"); continue }
            if tree.display != m.id { out.append("\(m.uuid) shows a workspace of another monitor") }
        }
        if Set(wm.activeSpace.values).count != mac.monitors.count { out.append("monitors share a workspace") }
        for w in mac.windows where mac.isOnScreen(w) && !w.fullscreen {
            guard let id = wm.registry.id(for: w.element) else { continue }
            guard let home = wm.homeWorkspace(of: id) else { out.append("\(id) belongs to no workspace"); continue }
            let monitor = wm.activeSpace.first { $0.value == home }?.key
            let covered = mac.monitors.contains { $0.id == monitor && $0.current != $0.desktop }
            let showing = monitor != nil && !covered
            if wm.registry.isFloating(id) {
                if wm.ws.floatHome[id] == nil { out.append("floating \(id) has no workspace of its own") }
                if showing, wm.screens.displayForAXRect(w.frame) != monitor { out.append("\(id) floats on another monitor than its workspace") }
            }
            if showing != mac.isSeen(w) { out.append("\(id) is \(showing ? "hidden" : "visible") at \(w.frame), its workspace is\(showing ? "" : "n't") showing") }
        }
        if let key = mac.keyWindow, mac.isOnScreen(key), !mac.isSeen(key) { out.append("typing goes to window \(key.id), which is hidden") }
        return out
    }

    @Test(arguments: Fuzz.shards, [WorkspaceMode.own, .macos])
    func theScreenAlwaysMakesSense(shard: Int, mode: WorkspaceMode) {
        for seed in Fuzz.only.map({ shard == 0 ? [$0] : [] }) ?? Array(Fuzz.seeds(shard).prefix(max(4, Fuzz.seedsPerShard / 4))) {
            var rng = SeededRNG(seed: seed)
            let monitors = Int.random(in: 1...3, using: &rng)
            FakeMac.run(monitors: monitors, only: mode) { mac, first in
                var wm = first
                var log: [String] = []
                var unplugged: [FakeMac.Monitor] = []
                // On half of them macOS takes a moment to carry out a focus change, and the next
                // key can come before that.
                var delays = SeededRNG(seed: seed &* 31)
                let slow = seed % 2 == 0
                if slow { mac.focusDelay = { Double.random(in: 0...0.3, using: &delays) } }
                for _ in 0..<60 {
                    if rng.chance(0.02) {
                        let crashed = rng.chance(0.5)
                        wm = mac.restart(wm, crashed: crashed)
                        log.append(crashed ? "crash and start again" : "restart")
                    } else if rng.chance(0.06), !mac.windows.contains(where: \.fullscreen) {
                        log.append(Self.replug(mac, wm, &unplugged, &rng))
                    } else {
                        log.append(Self.step(mac, wm, &rng))
                    }
                    mac.pump(wm)
                    if slow {
                        if rng.chance(0.5) {
                            mac.advance(Double.random(in: 0...0.3, using: &rng), wm)
                            continue
                        }
                        mac.advance(3, wm)
                        let shown = wm.activeSpace
                        mac.advance(1, wm)
                        if wm.activeSpace != shown {
                            Issue.record("seed \(seed): workspaces keep changing by themselves\n\(log.joined(separator: "\n"))")
                            return
                        }
                    } else {
                        mac.advance(0.5, wm)
                    }
                    if Fuzz.only != nil {
                        print("# \(mode) \(log.last!)")
                        print(Self.describe(mac, wm).map { "# \(mode)     \($0)" }.joined(separator: "\n"))
                    }
                    let found = Self.problems(mac, wm)
                    if !found.isEmpty {
                        Issue.record("seed \(seed): \(found.joined(separator: "; "))\n\(log.joined(separator: "\n"))")
                        return
                    }
                }
                mac.advance(3, wm)
                // With nothing going on, another pass must leave every window alone. Two first,
                // because a window that refuses its size is asked twice.
                for _ in 0..<2 {
                    wm.reconcileSpaces()
                    mac.pump(wm)
                }
                let writes = mac.frameWrites
                wm.reconcileSpaces()
                mac.pump(wm)
                #expect(mac.frameWrites == writes, "seed \(seed): an idle reconcile moved windows")
                guard wm.ownWorkspaces else { return }
                wm.showAllWindows()
                let lost = mac.windows.filter { mac.isOnScreen($0) && !mac.isSeen($0) }
                #expect(lost.isEmpty, "seed \(seed): quitting left \(lost.count) windows hidden\n\(Self.describe(mac, wm).joined(separator: "\n"))")
            }
        }
    }

    /// Everything worth knowing when replaying a seed.
    static func describe(_ mac: FakeMac, _ wm: WindowManager) -> [String] {
        func name(_ w: FakeMac.Window?) -> String { w.map { wm.registry.id(for: $0.element)?.description ?? "window \($0.id)" } ?? "nobody" }
        func short(_ space: SpaceID?) -> String { space.map { "\(WindowManager.workspaceNumber($0).map(UInt64.init) ?? $0)" } ?? "none" }
        let monitors = mac.monitors.map { "\($0.id): \(short(wm.activeSpace[$0.id]))\($0.current == $0.desktop ? "" : " covered")" }
        return ["keys to \(name(mac.keyWindow)), cached \(wm.focusedID?.description ?? "none"), \(monitors)"] + mac.windows.map { w in
            let id = wm.registry.id(for: w.element)
            return "  \(name(w)) app \(w.app.pid) in \(short(id.flatMap(wm.homeWorkspace(of:)))) on \(w.space) \(w.frame)"
                + (id.map { "\(wm.registry.isFloating($0) ? " floating" : "") \(wm.registry.away[$0].map { "\($0)" } ?? "")" } ?? " unmanaged")
                + (mac.isSeen(w) ? "" : " not seen")
        }
    }

    static func replug(_ mac: FakeMac, _ wm: WindowManager, _ unplugged: inout [FakeMac.Monitor],
                       _ rng: inout SeededRNG) -> String {
        if let monitor = unplugged.popLast() {
            mac.plug(monitor)
            mac.announceDisplayChange(wm)
            return "plug in \(monitor.uuid)"
        }
        if mac.monitors.count > 1 {
            let monitor = mac.unplug(Int.random(in: 1..<mac.monitors.count, using: &rng))
            unplugged.append(monitor)
            mac.announceDisplayChange(wm)
            return "unplug \(monitor.uuid)"
        }
        mac.locked = true
        wm.displaysWillSleep()
        mac.advance(60, wm)
        mac.locked = false
        mac.announceDisplayChange(wm)
        return "lock and unlock"
    }

    static func step(_ mac: FakeMac, _ wm: WindowManager, _ rng: inout SeededRNG) -> String {
        let visible = mac.windows.filter { mac.isSeen($0) && !$0.fullscreen }
        let some = visible.randomElement(using: &rng)
        let dir = [Direction.left, .right, .up, .down].randomElement(using: &rng)!
        func name(_ w: FakeMac.Window) -> String { wm.registry.id(for: w.element)?.description ?? "window \(w.id)" }

        if wm.ownWorkspaces, rng.chance(0.3) {
            let n = Int.random(in: 1...5, using: &rng)
            switch Int.random(in: 0..<12, using: &rng) {
            case 0...3:
                wm.switchToDesktop(n)
                return "workspace \(n)"
            case 4...6:
                wm.moveFocusedToDesktop(n)
                return "move workspace \(n)"
            case 7:
                wm.switchToDesktopRelative(n > 2 ? 1 : -1)
                return "workspace \(n > 2 ? "next" : "prev")"
            case 8:
                wm.switchToDesktopBack()
                return "workspace back_and_forth"
            case 9:
                wm.moveWorkspaceToMonitor(dir)
                return "move workspace to monitor \(dir)"
            default:
                guard let w = mac.windows.filter({ mac.isOnScreen($0) && !mac.isSeen($0) }).randomElement(using: &rng) else { return "-" }
                mac.click(w, wm)
                return "Cmd+Tab to \(name(w))"
            }
        }

        switch Int.random(in: 0..<30, using: &rng) {
        case 0...4 where mac.windows.count < 10:
            let app = rng.chance(0.4) ? mac.apps.randomElement(using: &rng) ?? mac.launch(wm) : mac.launch(wm)
            guard !app.hidden, app !== mac.finder else { return "-" }
            // Stagger them, or windows of one app would look like tabs of each other.
            let n = CGFloat(mac.windows.count)
            let w = mac.open(app, wm, frame: CGRect(x: 100 + 37 * n, y: 100 + 41 * n, width: 500 + n, height: 400),
                             front: rng.chance(0.8)) { w in
                if rng.chance(0.15) { w.minSize = CGSize(width: 700, height: 500) }
            }
            return "open \(name(w)) in app \(app.pid)"
        case 5, 6:
            guard let w = some else { return "-" }
            let label = "close \(name(w))"
            mac.close(w, wm)
            return label
        case 7, 8:
            guard let w = some else { return "-" }
            mac.minimize(w, wm)
            return "minimize \(name(w))"
        case 9, 10:
            guard let w = mac.windows.first(where: { $0.minimized && !$0.app.hidden }) else { return "-" }
            mac.unminimize(w, wm)
            return "unminimize \(name(w))"
        case 11:
            guard let w = some, !w.app.windows.contains(where: \.fullscreen) else { return "-" }
            w.app.hidden = true
            if mac.frontmost === w.app { mac.frontmost = nil }
            wm.appHidden(pid: w.app.pid)
            return "hide app \(w.app.pid)"
        case 12, 13:
            guard let app = mac.apps.first(where: \.hidden) else { return "-" }
            app.hidden = false
            wm.appShown(pid: app.pid)
            return "show app \(app.pid)"
        case 14...16:
            guard let w = some else { return "-" }
            mac.click(w, wm)
            return "click \(name(w))"
        case 17:
            wm.focusDirection(dir)
            return "focus \(dir)"
        case 18, 19:
            wm.moveDirection(dir)
            return "move \(dir)"
        case 20:
            wm.resizeFocused(dir, 60)
            return "resize \(dir)"
        case 21:
            wm.toggleFullscreen()
            return "zoom"
        case 22:
            wm.toggleFloatFocused()
            return "toggle float"
        case 23:
            wm.toggleWorkspaceFloat()
            return "toggle workspace float"
        case 24:
            if rng.chance(0.5) { wm.balanceFocusedDisplay() } else { wm.cycleLayout() }
            return "balance or cycle"
        case 25:
            guard let w = some, !mac.windows.contains(where: \.fullscreen) else { return "-" }
            mac.enterFullscreen(w, wm)
            return "fullscreen \(name(w))"
        case 26, 27:
            guard let w = mac.windows.first(where: \.fullscreen) else { return "-" }
            mac.leaveFullscreen(w, wm)
            return "leave fullscreen \(name(w))"
        case 28:
            guard let app = mac.apps.randomElement(using: &rng), app !== mac.finder,
                  !app.windows.contains(where: \.fullscreen) else { return "-" }
            mac.quit(app, wm)
            return "quit app \(app.pid)"
        default:
            guard !mac.windows.contains(where: \.fullscreen) else { return "-" }
            let m = Int.random(in: 0..<mac.monitors.count, using: &rng)
            let to = mac.monitors[m].current == mac.monitors[m].spaces[0].id ? 1 : 0
            mac.switchDesktop(m, to: to, wm)
            return "macOS desktop \(to) on monitor \(m)"
        }
    }
}

import AppKit

/// Everything the `CommandRouter` dispatches — the hotkey-driven command vocabulary —
/// plus the hotkey → action plumbing itself.
extension WindowManager {

    // MARK: - Hotkeys

    func handleHotkey(_ combo: KeyCombo) {
        guard let action = keymap.action(for: combo, mode: currentMode) else { return }
        Log.logger.debug("action \(String(describing: action)) [mode=\(currentMode)]")
        router.perform(action)
    }

    func applyKeymap() {
        hotkeys.setHotkeys(keymap.combos(for: currentMode))
    }

    // MARK: - Focus / move / resize

    func focusDirection(_ dir: Direction) {
        // Moving focus is harmless, so unlike the tile commands it works from anywhere: a
        // tile's slot, or the frame of whatever has focus (a float, a dialog, a fullscreen
        // window), or the middle of an empty desktop.
        var from = Self.untiledSource
        let source: CGRect?
        switch currentFocus() {
        case .tile(let id, let tree): (from, source) = (id, visibleFrames(on: tree.display)[id])
        case .float(let id):          source = registry.window(for: id)?.frame
        case .unmanaged(let window):  source = window.frame
        case .nothing:
            source = screens.screen(for: focusedDisplay()).map { screens.tilingAreaAX(for: $0, outerGap: 0) }
        }
        guard let source, let display = screens.displayForAXRect(source) else { return }

        let crossing = config.layout.focusWrapsMonitors
        let empty = crossing ? emptyDesktops(besides: display) : [:]
        var frames = visibleFrames(on: crossing ? nil : display).merging(empty.mapValues(\.frame)) { a, _ in a }
        frames[from] = source
        guard let next = BSPTree.adjacent(to: from, direction: dir, frames: frames) else { return }
        if let desktop = empty[next] { focusNothing(on: desktop.display) } else { focus(windowID: next) }
    }

    /// Stands in for a window that has no tile when looking for a neighbour. Real ids start at 1.
    private static let untiledSource = WinID(0)

    /// Visible desktops with nothing on them, keyed by a stand-in id so they can compete with
    /// windows for being the neighbour in some direction.
    private func emptyDesktops(besides display: DisplayID) -> [WinID: (display: DisplayID, frame: CGRect)] {
        var out: [WinID: (display: DisplayID, frame: CGRect)] = [:]
        for screen in screens.screens where screen.displayID != display && !fullscreenDisplays.contains(screen.displayID) {
            let tree = activeSpace[screen.displayID].flatMap { trees[$0] }
            guard tree?.windowIDs.isEmpty ?? true, tree?.workspaceFloat == nil else { continue }
            out[WinID(UInt.max - UInt(screen.displayID))] = (screen.displayID, screens.tilingAreaAX(for: screen, outerGap: 0))
        }
        return out
    }

    func moveDirection(_ dir: Direction) {
        guard let (fid, tree) = activeTarget() else { return }
        let empty = emptyDesktops(besides: tree.display)
        let frames = visibleFrames().merging(empty.mapValues(\.frame)) { a, _ in a }
        guard let next = BSPTree.adjacent(to: fid, direction: dir, frames: frames) else { return }
        if tree.contains(next) {
            tree.swap(fid, next)
            retile(tree)
            return
        }
        let target: BSPTree
        if let display = empty[next]?.display {
            target = ensureTree(space: activeSpace[display] ?? pseudoSpace(display), display: display)
        } else if let t = treeContaining(next) {
            target = t
            target.focused = next              // land beside the neighbour, not the last-used window
        } else { return }
        detach(fid, from: tree)
        insert(fid, into: target)
        focusedID = fid
        lastFocusedDisplay = target.display
        ws.lastFocus[target.space] = fid
        noteCurrentWorkspace()
        retile(tree)
        retile(target)
    }

    func resizeFocused(_ dir: Direction, _ px: CGFloat) {
        guard let (fid, tree) = activeTarget() else { return }
        tree.resize(fid, direction: dir, deltaPx: px, frames: desiredFrames)
        retile(tree)
    }

    // MARK: - Layout

    func preselect(_ orientation: Orientation) {
        guard let (_, tree) = activeTarget() else { return }
        tree.preselect = orientation
        emitHud(.preselect(orientation))
    }

    func toggleSplit() {
        guard let (fid, tree) = activeTarget() else { return }
        if let o = tree.toggleSplitOrientation(of: fid) { emitHud(.splitToggled(o)) }
        retile(tree)
    }

    func balanceFocusedDisplay() {
        guard let (_, tree) = activeTarget() else { return }
        tree.balance()
        retile(tree)
    }

    /// Snap the active desktop to the next preset in the configured cycle (tmux-style).
    func cycleLayout() {
        guard let (_, tree) = activeTarget() else { return }
        guard let next = LayoutPreset.next(after: tree.layoutPreset, in: resolvedPresetCycle()) else { return }
        tree.applyPreset(next, mainRatio: config.layout.mainRatio)
        retile(tree)
    }

    /// Snap the active desktop to a specific preset (e.g. bound to `layout tiled`).
    func setLayout(_ preset: LayoutPreset) {
        guard let (_, tree) = activeTarget() else { return }
        tree.applyPreset(preset, mainRatio: config.layout.mainRatio)
        retile(tree)
    }

    /// The configured preset cycle, parsed to enum cases. Unknown tokens are dropped;
    /// an empty/all-invalid list falls back to every preset so the hotkey always works.
    private func resolvedPresetCycle() -> [LayoutPreset] {
        let parsed = config.layout.presetCycle.compactMap(LayoutPreset.init(token:))
        return parsed.isEmpty ? LayoutPreset.allCases : parsed
    }

    // MARK: - Window state

    func toggleFullscreen() {
        guard let (fid, tree) = activeTarget() else { return }
        tree.zoomed = tree.zoomed == fid ? nil : fid
        emitHud(.zoom(on: tree.zoomed == fid))
        retile(tree)
    }

    func toggleFloatFocused() {
        switch currentFocus() {
        case .float(let fid):
            guard !registry.untileable.contains(fid) else { return }
            let display = displayForID(fid) ?? screens.displayIDs.first ?? 0
            let space = registry.window(for: fid).map { resolveSpace($0, display: display).space }
                ?? activeSpace[display] ?? pseudoSpace(display)
            setFloating(fid, false)
            ws.pinned.remove(fid)
            let tree = ensureTree(space: space, display: display)
            // In workspace-float mode this window becomes the lone tiled one. Toggling the mode
            // off keeps it tiled, so it is no longer one of the windows to bring back.
            tree.workspaceFloat?.floated.remove(fid)
            insert(fid, into: tree)
            retile(tree)
            emitHud(.float(on: false))
        case .tile(let fid, let tree):
            detach(fid, from: tree, newFocus: fid)            // keep focus on the window we float
            setFloating(fid, true, home: tree.space)
            // Re-floating a window that was manually tiled during workspace-float mode: put
            // it back in the set so toggle-off doesn't leave it stranded as a float.
            tree.workspaceFloat?.floated.insert(fid)
            retile(tree)
            emitHud(.float(on: true))
        case .unmanaged, .nothing:
            return
        }
        // The focused window is now a float (or newly tiled) — retile's internal notify only
        // fires for windows in the retiled tree, so push the overlay update explicitly here.
        notifyFocusOverlay(pulse: false)
    }

    /// Float the whole current desktop so windows drag freely; press again to snap every
    /// survivor back to the exact prior tiled layout. The tree empties while the mode is on,
    /// which makes it inert to retile/rehome/reap — new windows adopted meanwhile float too
    /// and tile in on toggle-off.
    func toggleWorkspaceFloat() {
        // `activeTarget()` can't resolve the target here — the tree is empty during the mode,
        // so derive the active desktop from the focused window's display directly.
        let display = focusedID.flatMap { displayForID($0) } ?? focusedDisplay()
        let space   = activeSpace[display] ?? pseudoSpace(display)
        let tree    = ensureTree(space: space, display: display)

        if tree.workspaceFloat == nil {
            // A queued startup restore for this Space would later clobber the layout we're
            // about to stash as the float snapshot — drop it.
            pendingRestore.removeValue(forKey: space)
            let ids = tree.enterWorkspaceFloat()
            for id in ids {
                setFloating(id, true, home: space)
                clearSlotBookkeeping(id, newFocus: id)               // keep focus on the float
            }
            Log.logger.info("workspace float ON: floated \(ids.count) window(s) on space \(space)")
        } else {
            var returning: [WinID] = []
            var away: Set<WinID> = tree.workspaceFloat?.savedAway.filter { registry.isAway($0) } ?? []
            // Deterministic order so leftover insertion order is stable across runs.
            for id in (tree.workspaceFloat?.floated ?? []).sorted(by: { $0.rawValue < $1.rawValue }) {
                guard let window = registry.window(for: id), registry.isFloating(id) else { continue }   // closed
                if registry.isAway(id) {                            // minimized meanwhile: keep its place
                    away.insert(id)
                    continue
                }
                let (real, sticky) = resolveSpace(window, display: displayForID(id) ?? display)
                if sticky || real != space { continue }             // dragged away → stays a float there
                returning.append(id)
            }
            for id in returning + Array(away) { setFloating(id, false) }
            tree.exitWorkspaceFloat(returning: returning, away: away,
                                    insertAt: InsertAt(rawValue: config.layout.insertAt) ?? .after,
                                    autoSplit: autoSplit, ratio: config.layout.defaultRatio)
            // Let the user's live focus win if it landed in the tree; else adopt the tree's
            // restored focus (cache only — never steal OS focus here).
            if let fid = focusedID, tree.contains(fid) {
                tree.focused = fid
            } else if let f = tree.focused {
                focusedID = f
            }
            Log.logger.info("workspace float OFF: tiled \(returning.count) window(s) on space \(space)")
        }
        retile(tree)
        notifyFocusOverlay(pulse: false)
        emitHud(.workspaceFloat(on: tree.workspaceFloat != nil))
    }

    func focusModeToggle() {
        // i3's mod+space (cycle focus between tiled/floating) — minimal: focus a floating
        // window if a tiled one is focused, else focus the focused tree's window.
        if case .float = currentFocus() {
            if let (tiled, _) = preferredActiveFocus() { focus(windowID: tiled); emitHud(.focusMode(floating: false)) }
        } else if let float = registry.floating.filter(isVisibleFloat).min(by: { $0.rawValue < $1.rawValue }) {
            // Visible ones only: focusing a float on another desktop would switch to it.
            focus(windowID: float)
            emitHud(.focusMode(floating: true))
        }
    }

    func closeFocused() {
        switch currentFocus() {                              // the destroyed notification cleans up
        case .tile(let id, _), .float(let id): registry.window(for: id)?.close()
        case .unmanaged(let window):           window.close()
        case .nothing:                         break
        }
    }

    // MARK: - Workspaces
    //
    // briarWM's own ones are in +Workspaces. The rest here is `workspaces: macos`.

    /// Switch the focused window's display to its `index`-th user desktop (1-based). The
    /// resulting `activeSpaceDidChange` notification drives reconcile + refocus.
    func switchToDesktop(_ index: Int) {
        if ownWorkspaces { return switchToWorkspace(index) }
        guard spaces.isAvailable else { return }
        let display = focusedDisplay()
        guard let ds = displayLayoutEntry(for: display),
              let target = userSpaceID(at: index, in: ds.spaces) else { return }
        spaces.setCurrentSpace(target, onDisplayUUID: ds.displayUUID)
    }

    /// Switch to the next (`step` = 1) or previous (`step` = -1) user desktop of the
    /// focused display, wrapping at the ends.
    func switchToDesktopRelative(_ step: Int) {
        if ownWorkspaces { return switchToWorkspaceRelative(step) }
        guard spaces.isAvailable else { return }
        let display = focusedDisplay()
        guard let ds = displayLayoutEntry(for: display) else { return }
        let user = ds.spaces.filter { $0.isUser }
        guard user.count > 1, let cur = user.firstIndex(where: { $0.id == ds.currentSpace }) else { return }
        let count = user.count
        let target = user[((cur + step) % count + count) % count]
        spaces.setCurrentSpace(target.id, onDisplayUUID: ds.displayUUID)
    }

    /// i3's `workspace back_and_forth`: return to the desktop that was visible before
    /// the last switch on the focused display.
    func switchToDesktopBack() {
        if ownWorkspaces { return switchToWorkspaceBack() }
        guard spaces.isAvailable else { return }
        let display = focusedDisplay()
        guard let last = lastSpace[display],
              let ds = displayLayoutEntry(for: display),
              ds.spaces.contains(where: { $0.id == last && $0.isUser }) else { return }
        spaces.setCurrentSpace(last, onDisplayUUID: ds.displayUUID)
    }

    /// Send the focused window to the `index`-th user desktop (1-based) on its display.
    /// Closes the gap on the source; pre-sizes the destination. Follows only if configured.
    func moveFocusedToDesktop(_ index: Int) {
        if ownWorkspaces { return moveFocusedToWorkspace(index) }
        guard spaces.isAvailable, let (fid, srcTree) = activeTarget(),
              let element = registry.window(for: fid)?.element,
              let wid = spaces.cgWindowID(for: element) else { return }
        let display = srcTree.display
        guard let ds = displayLayoutEntry(for: display),
              let target = userSpaceID(at: index, in: ds.spaces), target != srcTree.space else { return }

        spaces.moveWindow(wid, toSpace: target)           // window-server move (no AX frame change)
        // macOS 14.5 and later accept this call for another app's window and then ignore it.
        // Check before touching the layout, or the window gets sized for a desktop it isn't on.
        guard spaces.spaceIDs(for: wid).contains(target) else {
            Log.logger.warning("move workspace \(index): macOS ignored the move, leaving the window where it is")
            NSSound.beep()
            return
        }
        detach(fid, from: srcTree)                         // clears zoom/focus/frame bookkeeping
        let dst = ensureTree(space: target, display: display)
        // A window sent onto a floating desktop floats there rather than tiling in — skip the
        // insert and the forced off-screen retile (nothing to size).
        if adoptIntoWorkspaceFloat(fid, tree: dst) { retile(srcTree); return }
        insert(fid, into: dst)
        retile(srcTree)                                   // active source → gap closes
        retile(dst, force: true)                          // size it even though off-screen
        if config.layout.moveFollowsFocus { switchToDesktop(index) }
    }

    // MARK: - Gaps

    /// Runtime gaps tweak (`gaps inner +5` / `gaps outer -5`): applies immediately and
    /// lasts until `gaps reset` or a config reload — the file is never written.
    func adjustGaps(_ side: GapsSide, by delta: CGFloat) {
        var g = config.gaps
        switch side {
        case .inner: g.inner = max(0, g.inner + delta)
        case .outer: g.outer = max(0, g.outer + delta)
        }
        replaceGaps(g)
        retileAll()
    }

    /// Restore the config file's gaps (`gaps reset`).
    func resetGaps() {
        replaceGaps(baseGaps)
        retileAll()
    }

    // MARK: - Process / config

    func runExec(_ spec: String) {
        let command = config.exec[spec] ?? spec
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", command]
        task.environment = Self.execEnvironment(ProcessInfo.processInfo.environment)
        do { try task.run() } catch { Log.logger.error("exec failed: \(command): \(error)") }
    }

    /// An app opened from Finder or at login gets only the system's PATH, so a config that
    /// works from a terminal would fail to find Homebrew tools. Add the usual places.
    static func execEnvironment(_ base: [String: String]) -> [String: String] {
        var env = base
        var path = (base["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        let extra = ["/opt/homebrew/bin", "/usr/local/bin"] + (base["HOME"].map { ["\($0)/.local/bin"] } ?? [])
        path += extra.filter { !path.contains($0) }
        env["PATH"] = path.joined(separator: ":")
        return env
    }

    func reload() {
        // Dotfile tools delete the file and write it back. Treating that gap as "no config"
        // would drop the user's settings, so wait for the file to return.
        guard FileManager.default.fileExists(atPath: ConfigLoader.configURL.path) else {
            Log.logger.info("no config file to reload, keeping the current config")
            return
        }
        do {
            replaceConfig(try ConfigLoader.load())
        } catch {
            // Keep the working config — a typo mid-edit must not wipe the live keybindings.
            Log.logger.error("config reload failed: \(error) — keeping the current config")
            onConfigError?("\(error)")
            return
        }
        if (WorkspaceMode(token: config.workspaces) == .own) != ownWorkspaces {
            Log.logger.info("workspaces setting changed, restarting")
            restart()
            return
        }
        keymap = Keymap(config: config)
        exitMode()                         // new bindings start in default mode; clears the menu-bar label
        onConfigReloaded?(config)          // refresh the overlay's colors/metrics first…
        retileAll()                        // …then retile, which repositions the halo
        notifyFocusOverlay(pulse: false)   // reflect an enabled/disabled toggle immediately
        onConfigError?(nil)
        Log.logger.info("config reloaded")
    }

    func restart() { Relaunch.now() }

    // MARK: - Modes / debug

    func enterMode(_ name: String) {
        guard keymap.hasMode(name) else { return }
        currentMode = name
        applyKeymap()
        onModeChanged?(name)
        emitHud(.bindingMode(name))
    }

    func exitMode() {
        currentMode = Keymap.defaultMode
        applyKeymap()
        onModeChanged?(nil)
        onHudDismiss?()                    // don't leave "Resize mode" up after leaving it
    }

    func dumpTree() {
        guard let tree = activeSpace[focusedDisplay()].flatMap({ trees[$0] }) else { return }
        Log.logger.info("display \(tree.display) space \(tree.space)\(isActive(tree) ? " (active)" : "") focused=\(String(describing: tree.focused))\n\(tree.root?.describe() ?? "<empty>")")
    }
}

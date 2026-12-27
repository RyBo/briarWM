import ApplicationServices

/// Desktop (macOS Space) reconciliation and display reconfiguration: keeping each tree on
/// the display that owns its Space, re-homing windows that drifted, reaping dead windows,
/// and parking/restoring trees across monitor sleep/unplug.
extension WindowManager {

    /// The timer-driven backstop reconcile. When the window server's structural state is
    /// unchanged since the last tick — nothing appeared, closed, minimized, moved, or
    /// switched desktops — skip the whole sweep, so an idle system costs one CG call per
    /// tick instead of a per-app AX sweep. Notification-driven reconciles (Space switch,
    /// app activation, display reconfig, wake) call `reconcileSpaces` directly and never
    /// skip.
    func pollReconcile() {
        guard settling == nil else { return }
        let usable = screens.isUsable
        if !gate.allowsReconcile {
            // Self-heal: if every wake notification was missed, the first tick with a usable
            // display picks up again.
            if usable { settleSoon("display is back") }
            return
        }
        guard usable else {
            // The poll can fire between the displays going dark and the sleep notification
            // arriving, when every liveness signal is already garbage.
            displaysWillSleep()
            return
        }
        let snapshot = spaces.onscreenWindows()
        // A held-back reap needs its second look even if nothing moved since. So does a window
        // of an app that didn't answer when it was time to hide or show it.
        if let snapshot, snapshot == lastPollSnapshot, !gate.needsAnotherLook, !shouldRetryHiding(snapshot.windows) {
            Log.logger.trace("poll: window server unchanged — skip reconcile")
            // Costs nothing as long as the app in front is the one we think it is.
            if let pid = frontmostPID(), pid != focusedID.flatMap({ registry.window(for: $0)?.pid }) { checkKeyboard() }
            return
        }
        lastPollSnapshot = snapshot
        // The snapshot IS the on-screen set — seed the pass with it so
        // `reconcileSpaces` doesn't repeat the CG call. nil snapshot → let it capture.
        let ownsOnscreen = passOnscreen == nil
        if ownsOnscreen { passOnscreen = snapshot?.windows }
        defer { if ownsOnscreen { passOnscreen = nil } }
        reconcileSpaces()
    }

    /// Re-home every managed window whose real Space no longer matches the tree it's in,
    /// then re-tile the visible desktops. Active trees apply frames — closing the gap on
    /// the source desktop and sizing windows on the destination; hidden trees only
    /// recompute. No-op without Space support. Cheap enough for the backstop timer.
    ///
    /// `moveFocus` is true only for a genuine user-facing Space switch (the
    /// `activeSpaceDidChange` notification) — then focus is asserted onto the now-visible
    /// desktop. Every other caller (the backstop poll, app activation, display reconfig,
    /// settling) leaves it false so reconciliation only *repairs the focus cache* and never
    /// steals OS keyboard focus out from under the user.
    func reconcileSpaces(moveFocus: Bool = false) {
        guard readyToReconcile() else { return }
        refreshActiveSpaces()                          // (1) keep activeSpace fresh
        passFrames = snapshotVisibleFrames()           // one AX read per window for the whole pass
        defer { passFrames = nil }
        // One on-screen capture for the whole per-app loop + dedup — unless a caller
        // (the poll's snapshot seed) already holds one.
        let ownsOnscreen = passOnscreen == nil
        if ownsOnscreen { passOnscreen = spaces.onscreenWindows()?.windows }
        defer { if ownsOnscreen { passOnscreen = nil } }
        var dirty: Set<SpaceID> = []
        // First, so that a window on another macOS desktop isn't taken for a tab of one here.
        let looked = ownWorkspaces && gate.allowsDestructive
        if looked { sendAwayUnseen(dirty: &dirty) }

        // (2) Tab-aware discover/adopt/rebind/skip for every app: picks up windows whose
        // Space was hidden at startup, and keeps native tab groups to a single tile that
        // follows the front tab.
        for pid in Array(apps.keys) { reconcileApp(pid: pid, dirty: &dirty) }

        bringBackReturned(dirty: &dirty)

        // (3) Reap windows whose AX element is gone — the backstop for a missed/misdirected
        // destroy notification (Firefox). After the rebind pass above so a promoted sibling
        // rescues a dead front tab instead of being reaped + re-adopted. Needs only AX (not
        // Spaces), so it runs in pseudo-Space mode too.
        dirty.formUnion(reapDeadWindows())

        if ownWorkspaces {
            if !looked, gate.allowsDestructive { sendAwayUnseen(dirty: &dirty) }
            retileDirtyAndVisible(dirty)
            syncVisibility()
            dropEmptyWorkspaces()
            repairFocusCache(moveFocus: moveFocus)
            checkKeyboard()
            notifyFocusOverlay(pulse: false)
            return
        }

        guard spaces.isAvailable else {                // pseudo-Space mode: just apply adoptions
            retileDirtyAndVisible(dirty)
            notifyFocusOverlay(pulse: false)
            return
        }

        let layout = spaces.displayLayout()
        let spaceDisplay = Self.owners(in: layout)     // space → owning display
        restoreParkedTrees(spaceDisplay, dirty: &dirty)

        // Keep each tree on the display that currently owns its Space. Display ids and
        // space→display assignments both drift across a monitor reconnect, and a stale
        // `tree.display` silently breaks everything keyed off it: `isActive` (activeSpace is
        // keyed by display), `retile` (the screen is keyed by display), and new-window
        // placement. Re-pointing here makes the backstop poll self-heal what used to require
        // a briarWM restart.
        repointTreesToOwningDisplay(spaceDisplay, dirty: &dirty)
        // Destructive, so held during a settle (also covers sticky-float demotion, which lives
        // inside it). `repointTreesToOwningDisplay` and `applyPendingRestores` stay ungated —
        // structure-preserving and wanted while settling.
        if gate.allowsDestructive { rehomeDriftedWindows(layout, dirty: &dirty) }
        applyPendingRestores(dirty: &dirty)    // rebuild desktops whose windows just surfaced
        dropDeletedDesktops(spaceDisplay)

        retileDirtyAndVisible(dirty)
        repairFocusCache(moveFocus: moveFocus)
        notifyFocusOverlay(pulse: false)               // reposition/hide after a Space shuffle
    }

    /// Whether anything macOS reports can be trusted right now. The one choke point for every
    /// notification-driven caller: any of them can land in the gap before the sleep
    /// notification arrives, or in the middle of a reconnect.
    private func readyToReconcile() -> Bool {
        guard settling == nil else { return false }
        if !screens.isUsable { displaysWillSleep() }
        return gate.allowsReconcile
    }

    /// The part of a reconcile that concerns one app: windows and tabs it opened, and ones
    /// that are back in sight or on another desktop. Leaves reaping to the full pass, whose
    /// census needs to see every window.
    func reconcile(app pid: pid_t) {
        guard readyToReconcile(), apps[pid] != nil else { return }
        refreshActiveSpaces()
        var dirty: Set<SpaceID> = []
        if ownWorkspaces, gate.allowsDestructive { sendAwayUnseen(only: pid, dirty: &dirty) }
        reconcileApp(pid: pid, dirty: &dirty)
        bringBackReturned(only: pid, dirty: &dirty)
        if ownWorkspaces { return retile(dirty: dirty) }
        if spaces.isAvailable, gate.allowsDestructive {
            rehomeDriftedWindows(spaces.displayLayout(), only: pid, dirty: &dirty)
        }
        retile(dirty: dirty)
    }

    /// Re-point each tree at the display that currently owns its Space, marking any that moved dirty.
    private func repointTreesToOwningDisplay(_ spaceDisplay: [SpaceID: DisplayID], dirty: inout Set<SpaceID>) {
        for tree in trees.values {
            guard let d = spaceDisplay[tree.space], d != tree.display else { continue }
            Log.logger.info("re-point tree space \(tree.space): display \(tree.display) → \(d)")
            tree.display = d
            dirty.insert(tree.space)
        }
    }

    /// Re-home each tiled window whose real Space drifted from its tree (float one seen spanning
    /// every desktop twice running), marking both source and destination Spaces dirty.
    private func rehomeDriftedWindows(_ layout: [DisplaySpaces], only pid: pid_t? = nil, dirty: inout Set<SpaceID>) {
        func concerns(_ id: WinID) -> Bool { pid == nil || registry.window(for: id)?.pid == pid }
        let spaceDisplay = Self.owners(in: layout)
        let fullscreen = Set(layout.flatMap(\.spaces).filter { $0.type == SpaceInfo.fullscreenType }.map(\.id))
        // Phase 1: scan without re-homing. Float sticky windows inline (a single-window op),
        // but only *record* genuine drifts, grouped by (source tree, destination Space). The
        // grouping is computed against this stable snapshot of `trees` because phase 2's
        // `ensureTree` can add entries — a group must reflect the pre-move layout.
        var pending: [ObjectIdentifier: (src: BSPTree, dests: [SpaceID: Set<WinID>])] = [:]
        // Windows with no tile on a connected monitor: floats, and those of an unplugged one.
        for id in Array(registry.floating) + parkedTrees.flatMap(\.windowIDs) where !registry.isAway(id) && concerns(id) {
            if let space = desktop(of: id), fullscreen.contains(space) {
                sendAway(id, .fullscreen)
            }
        }
        for tree in Array(trees.values) {                 // snapshot: phase 2 mutates `trees`
            for id in tree.windowIDs where !registry.isFloating(id) && concerns(id) {
                guard let wid = serverID(of: id) else { continue }
                let ids = spaces.spaceIDs(for: wid)
                if ids.count > 1 {                        // sticky twice in a row → float it
                    guard stickyOnce.contains(id) else { stickyOnce.insert(id); continue }
                    Log.logger.info("float sticky window \(id) (spans \(ids.count) spaces twice running)")
                    detach(id, from: tree)
                    setFloating(id, true)
                    dirty.insert(tree.space)
                    continue
                }
                stickyOnce.remove(id)
                guard let real = ids.first, real != tree.space else { continue }
                // Native fullscreen moves a window to a desktop of its own. It will be back.
                if fullscreen.contains(real) {
                    sendAway(id, .fullscreen)
                    dirty.insert(tree.space)
                    continue
                }
                // If this fires every tick for windows you never moved, the window-server's
                // window→Space numbering disagrees with the managed-space dict key — see
                // SpacesManager.spaceID(from:) and switch the preferred key.
                pending[ObjectIdentifier(tree), default: (tree, [:])].dests[real, default: []].insert(id)
            }
        }

        // Phase 2: move each group as one intact subtree, so a whole desktop migrated at once
        // (lid close/open) keeps its arrangement instead of being re-inserted window-by-window.
        // A one-leaf group behaves exactly like the old single-window insert (via insertSubtree).
        for (src, dests) in pending.values {
            for (dstSpace, moved) in dests {
                guard let subtree = src.root?.pruned(keeping: { moved.contains($0) }) else { continue }
                src.removeAll(moved)
                for id in moved { clearSlotBookkeeping(id, newFocus: src.focused) }
                let dst = ensureTree(space: dstSpace, display: spaceDisplay[dstSpace] ?? src.display)
                if dst.workspaceFloat != nil {
                    // Destination is floating: each dragged-in window floats rather than tiling.
                    for id in moved { adoptIntoWorkspaceFloat(id, tree: dst) }
                } else {
                    dst.insertSubtree(subtree, focusedFrame: insertionHint(for: dst),
                                      autoSplit: autoSplit, ratio: config.layout.defaultRatio)
                }
                dirty.insert(src.space)
                dirty.insert(dstSpace)
                Log.logger.info("reconcile: moved \(moved.count) window(s) space \(src.space) → \(dstSpace) as intact subtree")
            }
        }
    }

    /// Refresh the visible Space per display from the window server (or pseudo-Spaces).
    /// Skip displays whose current Space isn't a user desktop: while the screen is locked
    /// the loginwindow Space is reported as current, and recording it would make `isActive`
    /// false for every real tree (tiling silently stops). Keeping the last-known-good user
    /// Space through the locked interval lets `settle()` restore tiling cleanly on unlock.
    func refreshActiveSpaces() {
        if spaces.isAvailable {
            for ds in spaces.displayLayout() {
                if ds.currentIsUserSpace { ws.desktops[ds.displayUUID] = ds.currentSpace }
                guard let d = ds.displayID else { continue }
                if ds.currentIsFullscreen { fullscreenDisplays.insert(d) } else { fullscreenDisplays.remove(d) }
                guard ds.currentIsUserSpace, !ownWorkspaces else { continue }
                if let old = activeSpace[d], old != ds.currentSpace { lastSpace[d] = old }
                activeSpace[d] = ds.currentSpace
            }
        }
        if ownWorkspaces { arrangeWorkspaces() }
        for d in screens.displayIDs where activeSpace[d] == nil { activeSpace[d] = pseudoSpace(d) }
    }

    /// Resolve the desktop a window currently lives on. `sticky` ⇒ it spans multiple
    /// Spaces (treat as floating). Falls back to the display's pseudo-Space.
    ///
    /// With briarWM's own workspaces that is the one it already belongs to, else the one it
    /// belonged to before a restart, else the one showing on `display`.
    func resolveSpace(_ window: AXWindow, display: DisplayID) -> (space: SpaceID, sticky: Bool) {
        if ownWorkspaces {
            let wid = spaces.isAvailable ? spaces.cgWindowID(for: window.element) : nil
            let onAll = wid.map { spaces.spaceIDs(for: $0).count > 1 } ?? false
            let home = registry.id(for: window.element).flatMap(homeWorkspace(of:))
                ?? wid.flatMap { ws.savedHome.removeValue(forKey: $0) }
            return (home ?? activeSpace[display] ?? pseudoSpace(display), onAll)
        }
        guard spaces.isAvailable, let wid = spaces.cgWindowID(for: window.element) else {
            return (pseudoSpace(display), false)
        }
        let ids = spaces.spaceIDs(for: wid)
        if ids.count > 1 { return (pseudoSpace(display), true) }
        return (ids.first ?? pseudoSpace(display), false)
    }

    /// One live AX frame read per visible tiled window — the pass snapshot backing
    /// `currentFrame(_:)` for the duration of a reconcile pass.
    private func snapshotVisibleFrames() -> [WinID: CGRect] {
        var out: [WinID: CGRect] = [:]
        for (_, id) in visibleTiledWindows() {
            if let f = registry.window(for: id)?.frame { out[id] = f }
        }
        return out
    }

    /// The current window-server layout entry for `display`, or nil when Space queries are
    /// unavailable or the display isn't in the layout.
    func displayLayoutEntry(for display: DisplayID) -> DisplaySpaces? {
        spaces.displayLayout().first { $0.displayID == display }
    }

    /// space → owning display. Drives both `reconcileSpaces` re-homing and parked-tree restoration.
    private static func owners(in layout: [DisplaySpaces]) -> [SpaceID: DisplayID] {
        var map: [SpaceID: DisplayID] = [:]
        for ds in layout {
            guard let d = ds.displayID else { continue }
            for s in ds.spaces { map[s.id] = d }
        }
        return map
    }

    /// Put back windows that are out of native fullscreen, and any whose un-minimize or unhide
    /// notification went missing.
    private func bringBackReturned(only pid: pid_t? = nil, dirty: inout Set<SpaceID>) {
        for id in registry.away.keys {
            guard let window = registry.window(for: id), pid == nil || window.pid == pid, window.exists else { continue }
            bringBack(id, focus: false, dirty: &dirty)      // stays away if there still is a reason
        }
    }

    /// Why a managed window can't be seen, asking macOS. nil if it can.
    func reasonAway(_ id: WinID) -> AwayReason? {
        guard let window = registry.window(for: id) else { return nil }
        if window.isMinimized { return .minimized }
        if apps[window.pid]?.isHidden ?? false { return .hiddenApp }
        if window.isFullscreen { return .fullscreen }
        if ownWorkspaces { return spaces.isAvailable ? whereabouts(of: id, in: spaces.displayLayout()) : nil }
        return isOnFullscreenSpace(id) ? .fullscreen : nil
    }

    /// The window can stop calling itself fullscreen before its desktop is gone.
    private func isOnFullscreenSpace(_ id: WinID) -> Bool {
        guard let space = desktop(of: id) else { return false }
        return spaces.displayLayout().contains { $0.spaces.contains { $0.id == space && $0.type == SpaceInfo.fullscreenType } }
    }

    /// The window-server id of a managed window.
    func serverID(of id: WinID) -> CGWindowID? { registry.serverID(of: id, lookUp: spaces.cgWindowID(for:)) }

    private func desktop(of id: WinID) -> SpaceID? {
        guard spaces.isAvailable, let wid = serverID(of: id) else { return nil }
        return spaces.spaceIDs(for: wid).first
    }

    /// Forget empty trees of desktops that no longer exist.
    private func dropDeletedDesktops(_ spaceDisplay: [SpaceID: DisplayID]) {
        for (space, tree) in trees where tree.isEmpty && tree.workspaceFloat == nil
            && !isActive(tree) && spaceDisplay[space] == nil { trees.removeValue(forKey: space) }
    }

    // MARK: - Dead-window reaping

    /// Remove managed windows whose AX element is gone — the backstop for a missed/misdirected
    /// `kAXUIElementDestroyed` (notably Firefox). Returns the Spaces that need a retile. Never
    /// reaps a merely hidden / off-Space / occluded window (their elements still answer AX).
    private func reapDeadWindows() -> Set<SpaceID> {
        // Everything registered: tiles, floats, windows that are away, and parked desktops.
        let all = registry.allIDs
        // A window macOS is showing is alive, and that list costs one call instead of one per
        // window. Only the ones out of sight need asking.
        let shown = passOnscreen ?? [:]
        let dead = all.filter { id in
            if let wid = serverID(of: id), shown[wid] != nil { return false }
            return registry.window(for: id).map(isDead) ?? false
        }
        let scanned = all.count

        // The gate weighs the census: an all-dead read is a window-server transition (drop to
        // settling, hold destructive ops), a partial mass-dead is the Firefox missed-destroy
        // backstop (confirm only on a timed second pass), and anything smaller reaps now. The
        // circuit breaker's continuity now has a time bound, and a prime can't survive a
        // sleep/wake — see `ReconcileGate`.
        let deadIDs = Set(dead)
        let wasSettling = gate.state == .settling
        switch gate.census(scanned: scanned, dead: deadIDs, now: now()) {
        case .unreliable:
            if !wasSettling && gate.state == .settling {
                Log.logger.info("all \(dead.count)/\(scanned) windows read dead — window-server transition, destructive reconcile deferred")
            }
            return []
        case .deferred:
            Log.logger.info("reap deferred: \(dead.count)/\(scanned) windows read dead at once")
            return []
        case .reap:
            if wasSettling { Log.logger.info("windows read alive (\(scanned - dead.count)/\(scanned)) — destructive reconcile resumed") }
        }

        var dirty: Set<SpaceID> = []
        for id in dead {
            Log.logger.info("reap dead window \(id)")
            if let tree = forget(id), trees[tree.space] === tree { dirty.insert(tree.space) }   // parked: recompute only
        }
        return dirty
    }

    /// True once a window is gone. Corroborate `!exists` with a missing window-server id when
    /// Spaces are available, so a momentarily-unresponsive (but alive) app isn't reaped.
    private func isDead(_ w: AXWindow) -> Bool {
        if w.exists { return false }
        if spaces.isAvailable { return spaces.cgWindowID(for: w.element) == nil }
        return true
    }

    // MARK: - Display reconfiguration

    /// Park trees whose display vanished instead of destroying their layout. They leave `trees`
    /// (so they never retile) and wait in `parkedTrees` for the monitor to return.
    func parkLostDisplays() {
        guard !ownWorkspaces else { return }   // its workspaces move to another monitor instead
        let valid = Set(screens.displayIDs)
        guard !valid.isEmpty else { return }   // every display gone (system sleeping): keep trees intact
        fullscreenDisplays.formIntersection(valid)
        if let last = lastFocusedDisplay, !valid.contains(last) { lastFocusedDisplay = nil }
        for (space, tree) in trees where !valid.contains(tree.display) {
            trees.removeValue(forKey: space)
            parkedTrees.append(tree)
            Log.logger.info("park tree space \(space) (display \(tree.display) gone)")
        }
        var dirty: Set<SpaceID> = []
        restoreParkedTrees(Self.owners(in: spaces.displayLayout()), dirty: &dirty)
    }

    /// Bring back parked trees whose display is connected again (keyed by Space, stable across
    /// a reconnect). Also part of every reconcile, since a Space can turn up on a display
    /// without another screen notification.
    private func restoreParkedTrees(_ spaceOwner: [SpaceID: DisplayID], dirty: inout Set<SpaceID>) {
        guard !parkedTrees.isEmpty else { return }
        let valid = Set(screens.displayIDs)
        var stillParked: [BSPTree] = []
        for tree in parkedTrees {
            guard let display = DisplayReconfig.restoreDisplay(
                    space: tree.space, originalDisplay: tree.display,
                    valid: valid, spaceOwner: spaceOwner) else {
                stillParked.append(tree); continue
            }
            restorePark(tree, onto: display)
            dirty.insert(tree.space)
        }
        parkedTrees = stillParked
    }

    /// Reinstate a parked tree on a (re)connected display. Prunes windows that closed while the
    /// monitor was gone, re-points the tree at `display` (its id may have changed), and folds
    /// into an existing tree if one already holds the Space. A tree emptied while parked is
    /// dropped (the caller leaves it out of `parkedTrees`).
    private func restorePark(_ tree: BSPTree, onto display: DisplayID) {
        tree.removeAll(Set(tree.allWindowIDs.filter { registry.window(for: $0) == nil }))
        // A workspace-float tree is empty by design; let it back through so its saved shape
        // isn't lost when its monitor returns.
        guard !tree.isEmpty || tree.workspaceFloat != nil else { return }
        tree.display = display
        // The parked tree has the layout worth keeping; add what the new one gained meanwhile.
        if let existing = trees[tree.space], existing !== tree, let gained = existing.root {
            for id in existing.allWindowIDs { tree.remove(id) }
            if tree.workspaceFloat != nil {
                existing.windowIDs.forEach { adoptIntoWorkspaceFloat($0, tree: tree) }
            } else {
                let away = existing.away
                tree.insertSubtree(gained, autoSplit: autoSplit, ratio: config.layout.defaultRatio)
                away.forEach { tree.sendAway($0) }
            }
        }
        trees[tree.space] = tree
        Log.logger.info("restore tree space \(tree.space) onto display \(display)")
    }
}

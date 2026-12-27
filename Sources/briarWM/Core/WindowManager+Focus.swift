import AppKit
import ApplicationServices

/// What has focus, where it goes when a window leaves, and the border and menu-bar state that
/// follow it.
extension WindowManager {

    /// Keep `focusedID` pointing at a window on a visible desktop. When the cache is already
    /// valid this is a no-op; otherwise it adopts the deterministic `preferredActiveFocus()`.
    /// Cache-only unless `moveFocus` (a genuine user Space switch) — so the backstop poll,
    /// app activation and display reconfig repair the cache without yanking OS focus. This
    /// also rescues a `focusedID` left pointing at a *parked* window (the old reassert no-op'd
    /// there because `treeContaining` skips parked trees).
    func repairFocusCache(moveFocus: Bool) {
        if let fid = focusedID, let tree = treeContaining(fid), isActive(tree) { return }
        if focusedFloat() != nil { return }   // a float is in no tree, but its focus is just as valid
        if focusedID == nil, frontmostPID() == getpid() { return }   // on an empty desktop on purpose
        guard let (id, tree) = preferredActiveFocus() else {
            // Nothing to focus here, e.g. an empty desktop. Don't keep naming a hidden window.
            focusedID = nil
            return
        }
        Log.logger.debug("focus repair: \(String(describing: focusedID)) → \(id) on display \(tree.display) space \(tree.space) [moveFocus=\(moveFocus)]")
        if moveFocus { focus(windowID: id) } else { setFocused(id) }
    }

    /// Update the focus cache without touching OS keyboard focus.
    func setFocused(_ id: WinID) {
        let changed = focusedID != id
        focusedID = id
        let tree = treeContaining(id)
        tree?.focused = id
        if changed, let display = tree?.display ?? displayForID(id) { lastFocusedDisplay = display }
        if ownWorkspaces, let home = homeWorkspace(of: id) {
            ws.lastFocus[home] = id
            noteCurrentWorkspace()
        }
        // Focusing another tile on a zoomed desktop ends the zoom. Otherwise the next retile
        // raises the zoomed window again and the keyboard goes to a window nobody can see.
        if let tree, let zoomed = tree.zoomed, zoomed != id {
            tree.zoomed = nil
            retile(tree)
        }
        notifyFocusOverlay(pulse: changed)   // pulse only on a real focus switch
    }

    // MARK: - Focus overlay

    /// The focused window's visible frame in **Cocoa** coordinates (the overlay's drawing
    /// space), or nil when the overlay must hide. Common hide cases: indicator disabled,
    /// nothing focused, a fullscreen/zoomed/minimized window (no border on something already
    /// filling the screen or stowed in the Dock).
    ///
    /// Tiled windows use their computed slot (`desiredFrames`) and hide when their desktop is
    /// hidden/parked (`isActive`). Floating windows aren't in any tree, so they resolve to
    /// their live AX frame and hide when their real Space isn't the active one on its display
    /// (the overlay panel joins all Spaces, so a float on a hidden desktop would otherwise
    /// bleed its border onto the current one). In pseudo-Space mode every window counts active.
    private func focusOverlayFrame() -> CGRect? {
        guard config.focusIndicator.enabled, let id = focusedID else { return nil }
        let ax: CGRect
        if registry.isFloating(id) {
            guard let window = registry.window(for: id), !registry.isAway(id),
                  !window.isFullscreen, ownWorkspaces ? isVisibleFloat(id) : floatIsOnActiveSpace(window),
                  let frame = window.frame else { return nil }
            ax = frame
        } else {
            guard let tree = treeContaining(id), isActive(tree) else { return nil }
            if id == tree.zoomed || registry.window(for: id)?.isFullscreen == true { return nil }
            guard let f = desiredFrames[id] ?? registry.window(for: id)?.frame else { return nil }
            ax = f
        }
        return Geometry.cocoaToAX(ax, primaryHeight: screens.primaryHeight)   // AX ⇄ Cocoa (self-inverse)
    }

    /// Whether a focused floating window sits on the active Space of its display, so its border
    /// isn't drawn over the current Space while the float lives on a hidden desktop. A sticky
    /// float (spanning every Space) is always visible. In pseudo-Space mode `resolveSpace` and
    /// `activeSpace` both collapse to the display's pseudo-Space, so this is always true —
    /// matching the fallback used elsewhere.
    private func floatIsOnActiveSpace(_ window: AXWindow) -> Bool {
        let display = displayForWindow(window)
        let (space, sticky) = resolveSpace(window, display: display)
        return sticky || activeSpace[display] == space
    }

    /// Push the current overlay state to the controller. `pulse` runs the border fade (real
    /// focus switch); position-only follows (retile/resize/Space change) pass `pulse: false`.
    func notifyFocusOverlay(pulse: Bool) {
        onFocusOverlayUpdate?(focusOverlayFrame(), pulse)
        refreshStickyState()
    }

    // MARK: - HUD / sticky state

    /// Flash a mode change on the bezel of the display the user is on. Gated by `hud.enabled`.
    /// Ships the visible frame in Cocoa coords, ready for the panel with no AX flip.
    func emitHud(_ event: HudEvent) {
        guard config.hud.enabled else { return }
        // Not just `focusedDisplay()`: a window that was floated a moment ago is in no tree.
        let display = focusedID.flatMap { displayForID($0) } ?? focusedDisplay()
        guard let screen = screens.screen(for: display) else { return }
        onHudEvent?(event, screen.visibleFrame)
    }

    /// The sticky modes in effect on the desktops you can see (a window zoomed, the focused
    /// window floating, or the desktop in workspace-float mode). Internal so the status item
    /// can seed from it before the first push.
    func currentStickyState() -> StickyState {
        StickyState(zoomed: trees.values.contains { isActive($0) && $0.zoomed != nil },
                    focusedFloating: focusedFloat().map { !registry.untileable.contains($0) } ?? false,
                    workspaceFloating: trees.values.contains { isActive($0) && $0.workspaceFloat != nil })
    }

    /// Recompute the sticky state and push it only when it changed. Called from the retile
    /// funnel and `notifyFocusOverlay`, so implicit clears (a zoomed window closed, a reconcile
    /// re-float, a Space switch) reach the status item without any new plumbing.
    func refreshStickyState() {
        let state = currentStickyState()
        guard state != lastStickyState else { return }
        lastStickyState = state
        onStickyStateChanged?(state)
    }

    /// The window a focus recovery should land on, chosen deterministically: the frontmost
    /// app's AX-focused window if it's tiled on an active tree (what the user is really
    /// looking at), else the remembered window on the display the user was working on. Never
    /// one on another monitor: switching to an empty desktop must not send focus elsewhere.
    /// Before anything has had focus, the lowest `(display, space)` wins, since `trees` is a
    /// Dictionary and `first(where:)` would pick an arbitrary one.
    func preferredActiveFocus() -> (WinID, BSPTree)? {
        if let element = liveFocusedWindow()?.element, let id = registry.id(for: element),
           let tree = treeContaining(id), isActive(tree) { return (id, tree) }
        let home = lastFocusedDisplay.flatMap { activeSpace[$0] == nil ? nil : $0 }
        let candidates = trees.values
            .filter { isActive($0) && $0.focused != nil && (home == nil || $0.display == home) }
            .sorted { ($0.display, $0.space) < ($1.display, $1.space) }
        if let tree = candidates.first, let id = tree.focused { return (id, tree) }
        return nil
    }

    /// What the user is in right now, which is what a command acts on.
    enum FocusTarget {
        case tile(WinID, BSPTree)       // on a visible desktop
        case float(WinID)               // one the user can see
        case unmanaged(AXWindow)        // a dialog, a fixed-size panel, a fullscreen window
        case nothing
    }

    /// Asks macOS rather than trusting `focusedID`, a cache fed by events that can come late or
    /// not at all, and that knows nothing about windows briarWM doesn't manage.
    ///
    /// Never falls back to some other tile. With a dialog or an empty desktop in front,
    /// guessing would zoom, resize or send away a window the user isn't looking at.
    func currentFocus() -> FocusTarget {
        refreshActiveSpaces()                                    // a switch may not have been announced yet
        // Right after our own focus change macOS still names the old window for a moment, and
        // keys pressed in quick succession must act on the new one.
        let landing = focusInFlight.map { now() < $0.until && $0.id == focusedID } ?? false
        if !landing, let live = liveFocusedWindow() {
            if registry.id(for: live.element) != focusedID || focusedID == nil { refreshFocus(pid: live.pid) }
            guard let id = registry.id(for: live.element), !registry.isAway(id) else { return .unmanaged(live) }
            // An app can keep focus with its window on a desktop that's no longer showing.
            guard isVisible(id) else { return .nothing }
            if focusedID != id { setFocused(id) }
        }
        if let fid = focusedID, let tree = treeContaining(fid), isActive(tree) { return .tile(fid, tree) }
        return focusedFloat().map { .float($0) } ?? .nothing
    }

    /// The (window, tree) a tile command should act on. nil means the command does nothing.
    func activeTarget() -> (WinID, BSPTree)? {
        guard case .tile(let id, let tree) = currentFocus() else { return nil }
        return (id, tree)
    }

    /// The focused window when it is a float the user can see, else nil.
    func focusedFloat() -> WinID? {
        guard let fid = focusedID, isVisibleFloat(fid) else { return nil }
        return fid
    }

    /// Whether the user can see this managed window: a tile on a visible desktop, or a float.
    func isVisible(_ id: WinID) -> Bool { treeContaining(id).map(isActive) ?? isVisibleFloat(id) }

    func isVisibleFloat(_ id: WinID) -> Bool {
        guard registry.isFloating(id), !registry.isAway(id),
              let window = registry.window(for: id) else { return false }
        if ownWorkspaces {
            guard let home = homeWorkspace(of: id) else { return true }      // on all of them
            return activeSpace.contains { $0.value == home && !fullscreenDisplays.contains($0.key) }
        }
        // Hidden only if macOS says so. When its desktop can't be read, assume the user sees it:
        // the other guess would hand its commands to a different window.
        guard spaces.isAvailable, let wid = serverID(of: id),
              case let ids = spaces.spaceIDs(for: wid), ids.count == 1 else { return true }
        return activeSpace.contains { $0.value == ids[0] && !fullscreenDisplays.contains($0.key) }
    }

    /// The window macOS itself says has focus right now, whether or not briarWM manages it.
    func liveFocusedWindow() -> AXWindow? {
        guard let pid = frontmostPID(), pid != getpid() else { return nil }
        return AXApplication.focusedWindow(of: apps[pid]?.element ?? AXUIElementCreateApplication(pid))
            .map { AXWindow(element: $0, pid: pid) }
    }

    /// The focused window closed or went out of sight. macOS only looks for another window of
    /// the same app and otherwise leaves the keyboard with nobody, so pass it to the window
    /// that took over the space.
    func handOffFocus(from pid: pid_t, in tree: BSPTree) {
        if ownWorkspaces, isActive(tree) {
            ws.quietUntil = now().addingTimeInterval(0.4)
            // macOS doesn't know about our workspaces and may have picked a hidden window.
            if let live = liveFocusedWindow(), let id = registry.id(for: live.element),
               !registry.isAway(id), !isVisible(id) {
                focusWorkspace(tree.space)
                return
            }
        }
        guard isActive(tree), let heir = tree.focused else { return }
        if apps[pid] != nil {
            guard frontmostPID() == pid else { return }          // the user is already somewhere else
            // The app put one of its other windows here in front, or one we are about to hear of.
            if let next = apps[pid]?.focusedWindow() {
                guard let id = registry.id(for: next), !tree.contains(id) else { return }
            }
        }
        focus(windowID: heir)
    }

    /// Leave the keyboard with no window at all, for an empty desktop. Otherwise what the user
    /// types there goes to whatever window they just left.
    func focusNothing(on display: DisplayID) {
        expectFocus(on: nil)
        focusedID = nil
        lastFocusedDisplay = display
        noteCurrentWorkspace()
        spaces.focusSelf()
        notifyFocusOverlay(pulse: false)
    }

    /// Assert OS keyboard focus onto a managed window (and update the cache).
    func focus(windowID id: WinID) {
        guard let window = registry.window(for: id) else { return }
        expectFocus(on: id)
        setFocused(id)
        // Bring the target's process frontmost and make its window key. On macOS 14+ this
        // SkyLight path is the only reliable cross-app focus transfer; activate() is only a
        // fallback for when the private symbols are unavailable (and is itself unreliable).
        if !spaces.raiseAndFocus(window.element, pid: window.pid) {
            NSRunningApplication(processIdentifier: window.pid)?.activate()
        }
        window.focus()   // AX: mark the window main/focused and raise within its app
    }

    // MARK: - Whose focus change is it?

    private func expectFocus(on id: WinID?) {
        let last = focusInFlight
        last?.cancelCheck()
        overtaken.removeAll { $0.until <= now() }
        var left = last?.left ?? []
        left.formUnion([focusedID, last?.id].compactMap { $0 })
        if let id { left.remove(id) }
        var tries = 1
        if let last {
            if last.id == id { tries = last.tries + 1 } else { overtaken.append((last.id, now().addingTimeInterval(3))) }
        }
        focusInFlight = FocusFlight(id: id, until: now().addingTimeInterval(FocusFlight.patience), left: left, tries: tries,
                                    cancelCheck: after(FocusFlight.patience) { [weak self] in self?.checkArrival() })
    }

    private func endFlight() {
        focusInFlight?.cancelCheck()
        focusInFlight = nil
    }

    enum FocusChange { case ours, theirs }

    /// macOS says `id` has the keyboard. Who did that, briarWM or the user (or the app)? nil if
    /// it doesn't matter, because we have since asked for something else.
    func whoseFocusChange(_ id: WinID) -> FocusChange? {
        if focusInFlight?.id == id {
            endFlight()
            return .ours
        }
        let late = overtaken.firstIndex { $0.id == id && $0.until > now() }
        if let late { overtaken.remove(at: late) }
        if let flight = focusInFlight, now() < flight.until { return nil }
        return late == nil ? .theirs : .ours
    }

    /// briarWM itself came to the front, which it does only in `focusNothing`.
    func keyboardIsOurs() {
        if let flight = focusInFlight {
            if flight.id == nil { endFlight() }
            return
        }
        // Too late: a window has been given the keyboard since.
        guard let late = overtaken.firstIndex(where: { $0.id == nil && $0.until > now() }) else { return }
        overtaken.remove(at: late)
        if let id = focusedID, isVisible(id) { focus(windowID: id) }
    }

    /// Our focus change should have been carried out by now. A slow app can need longer, and what
    /// the user types must not end up in a window that is out of sight.
    private func checkArrival() {
        guard let flight = focusInFlight else { return }
        let live = liveFocusedWindow().flatMap { registry.id(for: $0.element) }
        let nobody = frontmostPID() == getpid()
        let hidden = ownWorkspaces && live.map { !registry.isAway($0) && !isVisible($0) } ?? false
        let arrived = flight.id == nil ? nobody : live == flight.id
        guard !arrived, hidden || nobody, settling == nil, gate.allowsReconcile else { return endFlight() }

        if hidden, let live, !flight.left.contains(live), app(of: live) != flight.id.flatMap(app(of:)) {
            endFlight()                             // the user went somewhere else meanwhile
            followFocus(to: live)
        } else if flight.tries < FocusFlight.maxTries, flight.id.map(isVisible) ?? true {
            if let id = flight.id { focus(windowID: id) } else { focusNothing(on: focusedDisplay()) }
        } else {
            endFlight()
            if hidden, flight.id != nil { focusNothing(on: focusedDisplay()) }
        }
    }

    private func app(of id: WinID) -> pid_t? { registry.window(for: id)?.pid }
}

/// A focus change briarWM has asked macOS for.
///
/// It happens a moment later, and until then macOS names the old window. A quick second change
/// can even see the first one arrive after it. All of that looks just like the user switching
/// apps, and following it would take them back to the workspace they just left.
struct FocusFlight {
    /// nil: nobody gets the keyboard.
    let id: WinID?
    /// Until then our own idea of the focus is better than what macOS says.
    let until: Date
    /// Windows that had the keyboard before, or were asked for before this one.
    var left: Set<WinID>
    let tries: Int
    let cancelCheck: () -> Void

    static let patience: TimeInterval = 0.4
    static let maxTries = 3
}

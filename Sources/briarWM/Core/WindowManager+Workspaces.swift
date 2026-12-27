import AppKit

/// What briarWM keeps track of to run its own workspaces.
struct WorkspaceState {
    /// Windows put out of sight because their workspace isn't showing, and where they sit.
    var hidden: [WinID: CGRect] = [:]
    /// The workspace each floating window belongs to. A tile belongs to its tree's.
    var floatHome: [WinID: SpaceID] = [:]
    /// Windows macOS shows on every desktop. They are never hidden.
    var pinned: Set<WinID> = []
    /// The monitor each workspace lives on, by UUID. It keeps living there while that monitor
    /// is unplugged, so it can go back.
    var monitor: [SpaceID: String] = [:]
    /// What each monitor has shown, by UUID, the latest last. Undocking and docking again adds
    /// and removes workspaces, and each monitor should go back to what it had.
    var shown: [String: [SpaceID]] = [:]
    var current: SpaceID?
    var previous: SpaceID?
    var lastFocus: [SpaceID: WinID] = [:]
    /// The macOS desktop each monitor was last on, by UUID. A fullscreen window covers it.
    var desktops: [String: SpaceID] = [:]
    /// From the layout file: where windows that haven't been adopted yet belong.
    var savedHome: [WindowServerID: SpaceID] = [:]
    var savedFrames: [WindowServerID: CGRect] = [:]
    /// Until then macOS may still be picking a window to replace one that just went away.
    var quietUntil = Date.distantPast
    var cancelFollow: (() -> Void)?
    /// When to look again for a window that isn't where it should be, and the wait after that.
    var retryHiding = Date.distantPast
    var retryDelay: TimeInterval = 0
}

/// A workspace as the menu shows it.
struct WorkspaceEntry: Equatable {
    let number: Int
    let showing: Bool
    let apps: [String]

    /// "3: Mail, Safari and 2 more"
    var title: String {
        if apps.isEmpty { return "\(number): empty" }
        let more = apps.count > 4 ? " and \(apps.count - 3) more" : ""
        return "\(number): " + apps.prefix(more.isEmpty ? 4 : 3).joined(separator: ", ") + more
    }
}

/// briarWM's own workspaces, numbered across all monitors like i3's.
///
/// macOS offers no reliable way to switch desktops or to send another app's window to one. So a
/// workspace here is a tree like any other, and the windows of one that isn't showing wait in a
/// bottom corner of a monitor, as far out as macOS allows (see `Geometry.hidingSpot`).
///
/// The rest of briarWM only sees a different source for "which desktops exist, which are
/// showing, and which one is this window on": `trees`, `activeSpace` and `resolveSpace`.
extension WindowManager {

    // MARK: - Numbers

    /// Workspaces share the key type of macOS desktops. This bit keeps the two apart.
    private static let workspaceBit: SpaceID = 1 << 61

    static func workspace(_ n: Int) -> SpaceID { workspaceBit | SpaceID(max(1, n)) }
    static func workspaceNumber(_ space: SpaceID) -> Int? {
        space & workspaceBit != 0 && space < workspaceBit << 1 ? Int(space ^ workspaceBit) : nil
    }

    // MARK: - Workspaces and monitors

    /// Give every workspace a monitor and every monitor a workspace to show. One whose monitor is
    /// unplugged moves to a monitor that is left, and goes back when its own returns. The one in
    /// use stays in view, the others wait hidden. Changes nothing when everything already fits.
    func arrangeWorkspaces() {
        guard let main = screens.screens.first else { return }
        let byUUID = Dictionary(screens.screens.map { ($0.uuid, $0.displayID) }, uniquingKeysWith: { a, _ in a })
        let connected = Set(screens.displayIDs)
        for tree in trees.values {
            let lost = !connected.contains(tree.display)
            let home = ws.monitor[tree.space].flatMap { byUUID[$0] }
            let display = home ?? (lost ? main.displayID : tree.display)
            if tree.display != display { tree.display = display }
            if lost, home == nil, tree.space == ws.current { setShowing(tree.space, on: display) }
        }
        activeSpace = activeSpace.filter { trees[$0.value]?.display == $0.key }
        for screen in screens.screens where activeSpace[screen.displayID] == nil {
            let here = trees.values.filter { $0.display == screen.displayID }.map(\.space).sorted()
            let last = ws.shown[screen.uuid]?.last { here.contains($0) }
            let space = last ?? here.first ?? openWorkspace(nil, on: screen.displayID).space
            setShowing(space, on: screen.displayID)
        }
        fullscreenDisplays.formIntersection(connected)
        if let last = lastFocusedDisplay, !connected.contains(last) { lastFocusedDisplay = nil }
    }

    /// nil means the lowest number not in use.
    @discardableResult
    func openWorkspace(_ space: SpaceID?, on display: DisplayID) -> BSPTree {
        let space = space ?? Self.workspace((1...).first { trees[Self.workspace($0)] == nil } ?? 1)
        ws.monitor[space] = screens.screen(for: display)?.uuid
        return ensureTree(space: space, display: display)
    }

    private func setShowing(_ space: SpaceID, on display: DisplayID) {
        activeSpace[display] = space
        if let uuid = screens.screen(for: display)?.uuid {
            ws.shown[uuid] = (ws.shown[uuid] ?? []).filter { $0 != space && trees[$0] != nil } + [space]
        }
    }

    /// An empty workspace exists only while you're looking at it.
    func dropEmptyWorkspaces() {
        let inUse = Set(ws.floatHome.values)
        for (space, tree) in trees where tree.isEmpty && !isShowing(space) && !inUse.contains(space)
            && tree.workspaceFloat?.savedRoot == nil {
            trees.removeValue(forKey: space)
            ws.monitor.removeValue(forKey: space)
            ws.lastFocus.removeValue(forKey: space)
        }
    }

    private func isShowing(_ space: SpaceID) -> Bool { activeSpace.contains { $0.value == space } }

    /// Its monitor is taken up by a fullscreen window right now.
    private func isCovered(_ space: SpaceID) -> Bool {
        activeSpace.contains { $0.value == space && fullscreenDisplays.contains($0.key) }
    }

    /// The workspace a managed window belongs to. nil if it's on all of them.
    func homeWorkspace(of id: WinID) -> SpaceID? {
        guard registry.window(for: id) != nil else { return nil }
        return treeHolding(id)?.space ?? ws.floatHome[id]
            ?? trees.values.first { $0.workspaceFloat?.savedAway.contains(id) ?? false }?.space
    }

    // MARK: - Switching

    /// Show a workspace on the monitor it lives on, or open it on the one in use, and move the
    /// keyboard there.
    ///
    /// `guided` if macOS is on its way to the right desktop by itself.
    func showWorkspace(_ space: SpaceID, focusing wanted: WinID? = nil, guided: Bool = false) {
        stopFollowing()
        let tree = trees[space] ?? openWorkspace(space, on: focusedDisplay())
        let display = tree.display
        if activeSpace[display] != space {
            Log.logger.debug("show workspace \(Self.workspaceNumber(space) ?? 0) on display \(display)")
            noteVisibleFloats()                  // they come back where they are now
            setShowing(space, on: display)
        }
        if fullscreenDisplays.contains(display), !guided { leaveFullscreen(on: display) }
        // Bring its windows in and in front before the others leave, so the desktop picture
        // doesn't flash in between.
        retile(tree)
        syncVisibility(hide: false)
        returnFloats()
        let empty = !focusWorkspace(space, preferring: wanted)
        syncVisibility()
        dropEmptyWorkspaces()
        scheduleLayoutSave()
        if empty, let n = Self.workspaceNumber(space) { emitHud(.emptyWorkspace(n)) }
    }

    /// Go back to the macOS desktop behind a fullscreen window. macOS announces it when it's done,
    /// and that puts the windows in place.
    private func leaveFullscreen(on display: DisplayID) {
        guard let entry = displayLayoutEntry(for: display),
              let desktop = ws.desktops[entry.displayUUID] ?? userSpaceID(at: 1, in: entry.spaces) else { return }
        spaces.setCurrentSpace(desktop, onDisplayUUID: entry.displayUUID)
    }

    func switchToWorkspace(_ n: Int) {
        refreshActiveSpaces()
        let space = Self.workspace(n)
        guard activeSpace[focusedDisplay()] != space || fullscreenDisplays.contains(focusedDisplay()) else { return }
        showWorkspace(space)
    }

    /// The next or previous workspace on the monitor in use, wrapping at the ends.
    func switchToWorkspaceRelative(_ step: Int) {
        refreshActiveSpaces()
        let display = focusedDisplay()
        let here = trees.values.filter { $0.display == display }.map(\.space).sorted()
        guard here.count > 1, let i = activeSpace[display].flatMap(here.firstIndex(of:)) else { return }
        showWorkspace(here[(i + step + here.count) % here.count])
    }

    func switchToWorkspaceBack() {
        refreshActiveSpaces()
        if let previous = ws.previous { showWorkspace(previous) }
    }

    /// Send the focused window, tiled or floating, to workspace `n`.
    func moveFocusedToWorkspace(_ n: Int) {
        let space = Self.workspace(n)
        let id: WinID, source: SpaceID
        switch currentFocus() {
        case .tile(let tile, let tree): (id, source) = (tile, tree.space)
        case .float(let float):
            guard let home = ws.floatHome[float] else { return }        // it's on all of them
            (id, source) = (float, home)
        case .unmanaged, .nothing: return
        }
        guard space != source else { return }
        let target = trees[space] ?? openWorkspace(space, on: focusedDisplay())
        noteVisibleFloats()
        if let tree = treeContaining(id) {
            detach(id, from: tree)
            if !adoptIntoWorkspaceFloat(id, tree: target) { insert(id, into: target) }
            retile(tree)
        } else {
            trees[source]?.workspaceFloat?.floated.remove(id)
            ws.floatHome[id] = space
            if isShowing(space), !isCovered(space) { placeFloat(id) }
        }
        ws.lastFocus[space] = id
        retile(target)
        if config.layout.moveFollowsFocus {
            showWorkspace(space, focusing: id)
        } else {
            focusWorkspace(source, except: id)      // before it leaves with the keyboard
            syncVisibility()
            scheduleLayoutSave()
        }
    }

    /// Move the workspace in use, windows and all, to the next monitor in a direction.
    func moveWorkspaceToMonitor(_ dir: Direction) {
        guard ownWorkspaces else { NSSound.beep(); return }
        refreshActiveSpaces()
        let from = focusedDisplay()
        let frames = Dictionary(uniqueKeysWithValues: screens.screens.map { (WinID(UInt($0.displayID)), screens.frameAX(of: $0)) })
        guard let space = activeSpace[from], let tree = trees[space],
              let next = BSPTree.adjacent(to: WinID(UInt(from)), direction: dir, frames: frames),
              let target = screens.screen(for: DisplayID(next.rawValue)) else { return }
        noteVisibleFloats()
        ws.monitor[space] = target.uuid
        tree.display = target.displayID
        activeSpace.removeValue(forKey: from)
        ws.shown = ws.shown.mapValues { $0.filter { $0 != space } }
        setShowing(space, on: target.displayID)
        arrangeWorkspaces()                         // finds the old monitor something to show
        retileAll()
        showWorkspace(space)
    }

    // MARK: - Focus

    /// Give the keyboard to the window last used on a workspace. If it has none, nobody gets it
    /// and this returns false.
    @discardableResult
    func focusWorkspace(_ space: SpaceID, preferring wanted: WinID? = nil, except gone: WinID? = nil) -> Bool {
        guard let tree = trees[space] else { return false }
        func usable(_ id: WinID) -> Bool { id != gone && !registry.isAway(id) && homeWorkspace(of: id) == space }
        let floats = registry.floating.filter(usable).sorted { $0.rawValue > $1.rawValue }
        let candidates = [wanted, ws.lastFocus[space], tree.focused].compactMap { $0 } + tree.windowIDs + floats
        if let id = candidates.first(where: usable) {
            focus(windowID: id)
            return true
        }
        focusNothing(on: tree.display)
        return false
    }

    /// Keep track of the workspace in use, for `back_and_forth` and the menu bar.
    func noteCurrentWorkspace() {
        guard ownWorkspaces, let now = activeSpace[focusedDisplay()], now != ws.current else { return }
        ws.previous = ws.current
        ws.current = now
        onWorkspaceChanged?(Self.workspaceNumber(now))
    }

    /// Cmd+Tab, the Dock or a link brought up a window whose workspace isn't showing, so go
    /// there, as macOS does with its desktops. But when the window in use closes, macOS picks
    /// another by itself, maybe a hidden one, and then the user should stay. The two look the
    /// same at first, so check a moment later. Within one app it takes longer to tell.
    ///
    /// `late`: we asked for this ourselves and then for something else, so stay as well.
    func followFocus(to id: WinID, late: Bool = false) {
        stopFollowing()
        let left = focusedID
        let sameApp = left.flatMap { registry.window(for: $0)?.pid } == registry.window(for: id)?.pid
        ws.cancelFollow = after(sameApp ? 0.2 : 0.05) { [weak self] in self?.finishFollow(to: id, from: left, late: late) }
    }

    private func stopFollowing() {
        ws.cancelFollow?()
        ws.cancelFollow = nil
    }

    private func finishFollow(to id: WinID, from left: WinID?, late: Bool) {
        ws.cancelFollow = nil
        // With a focus change of ours on its way, `checkArrival` sorts it out.
        guard settling == nil, gate.allowsReconcile, focusInFlight == nil, !registry.isAway(id), !isVisible(id),
              liveFocusedWindow().flatMap({ registry.id(for: $0.element) }) == id,
              let home = homeWorkspace(of: id) else { return }
        let leftClosed = left.map { !isStillOpen($0) } ?? false
        let stay = late || leftClosed || now() < ws.quietUntil
        Log.logger.debug("focus went to hidden \(id): \(stay ? "stay" : "follow")")
        if stay {
            if let here = activeSpace[focusedDisplay()] { focusWorkspace(here, except: leftClosed ? left : nil) }
            focusInFlight?.left.insert(id)
            return
        }
        // If a fullscreen window is in the way, macOS already leaves it to show this window. But
        // it only knows about that if the window is on the same monitor.
        let guided = isOnDesktop(of: home, id)
        if !isShowing(home) || !guided { showWorkspace(home, focusing: id, guided: guided) }
    }

    /// Whether a hidden window waits on the monitor its workspace is on, and not on another.
    private func isOnDesktop(of home: SpaceID, _ id: WinID) -> Bool {
        guard let display = trees[home]?.display, let entry = displayLayoutEntry(for: display),
              let wid = serverID(of: id) else { return false }
        let on = spaces.spaceIDs(for: wid)
        return entry.spaces.contains { on.contains($0.id) }
    }

    /// If what the user types goes to a hidden window, sort that out. Catches whatever the
    /// notifications missed.
    func checkKeyboard() {
        guard ownWorkspaces, ws.cancelFollow == nil, focusInFlight == nil, let live = liveFocusedWindow(), let id = registry.id(for: live.element),
              !registry.isAway(id), !isVisible(id) else { return }
        followFocus(to: id)
    }

    private func isStillOpen(_ id: WinID) -> Bool {
        guard let window = registry.window(for: id), !registry.isAway(id) else { return false }
        // The list can still have one that is gone, and an app one that is on its way out.
        if let shown = spaces.onscreenWindows(), let wid = serverID(of: id), shown.windows[wid] == nil { return false }
        return window.exists
    }

    // MARK: - Hiding and showing

    /// Put every window on screen or out of sight, whichever its workspace calls for.
    func syncVisibility(hide: Bool = true) {
        guard ownWorkspaces, settling == nil, gate.allowsReconcile else { return }
        let showing = Set(activeSpace.values)
        // Asking an app that hangs takes a second, so don't do it for each of its windows.
        var silent: Set<pid_t> = []
        func hideUnlessSilent(_ id: WinID) {
            guard let pid = registry.window(for: id)?.pid, !silent.contains(pid) else { return }
            if !conceal(id) { silent.insert(pid) }
        }
        for id in registry.allIDs where !registry.isAway(id) {
            guard let home = homeWorkspace(of: id) else { continue }
            if isCovered(home) {
                // Those behind the fullscreen window can stay. One that came from another
                // monitor would still be in view there.
                if ws.hidden[id] == nil, isOnAnotherMonitor(id, than: home) { hideUnlessSilent(id) }
            } else if showing.contains(home) {
                let wasHidden = ws.hidden.removeValue(forKey: id) != nil
                // Tiles are placed by `retile`.
                if registry.isFloating(id), wasHidden || isListedInSight(id) == false { placeFloat(id) }
            } else if hide, ws.hidden[id] == nil || passOnscreen != nil {   // checking costs nothing then
                hideUnlessSilent(id)
            }
        }
    }

    /// Going by the list of windows on screen, if this pass has one with the window in it.
    private func isListedInSight(_ id: WinID) -> Bool? {
        serverID(of: id).flatMap { passOnscreen?[$0] }.map { !Geometry.isOutOfSight($0, monitors: screens.framesAX) }
    }

    /// Whether some window is in view that shouldn't be or the other way round, because its app
    /// didn't listen. Says so less and less often, as the app may never do.
    func shouldRetryHiding(_ onscreen: [WindowServerID: CGRect]) -> Bool {
        guard ownWorkspaces else { return false }
        let monitors = screens.framesAX
        let astray = registry.allIDs.contains { id in
            guard !registry.isAway(id), let home = homeWorkspace(of: id), !isCovered(home),
                  let frame = serverID(of: id).flatMap({ onscreen[$0] }) else { return false }
            return isShowing(home) == Geometry.isOutOfSight(frame, monitors: monitors)
        }
        guard astray else {
            ws.retryDelay = 0
            return false
        }
        guard now() >= ws.retryHiding else { return false }
        ws.retryDelay = min(max(ws.retryDelay * 2, 1), 30)
        ws.retryHiding = now().addingTimeInterval(ws.retryDelay)
        return true
    }

    private func isOnAnotherMonitor(_ id: WinID, than home: SpaceID) -> Bool {
        // What is behind a fullscreen window isn't in the list of windows on screen.
        if let shown = passOnscreen, let wid = serverID(of: id) { return shown[wid] != nil }
        return registry.window(for: id).map(displayForWindow) != trees[home]?.display
    }

    /// Move a window out of sight, unless it already is. False if its app doesn't answer.
    @discardableResult
    func conceal(_ id: WinID) -> Bool {
        let monitors = screens.framesAX
        // The window list says where it is for free. Ask the app only when that looks wrong,
        // since the list can be older than our own last move.
        if ws.hidden[id] != nil, let seen = serverID(of: id).flatMap({ passOnscreen?[$0] }),
           Geometry.isOutOfSight(seen, monitors: monitors) {
            ws.hidden[id] = seen
            return true
        }
        guard let frame = registry.window(for: id)?.frame else { return false }
        guard let display = homeWorkspace(of: id).flatMap({ trees[$0]?.display }),
              let home = screens.screen(for: uncovered(display)) else { return true }
        ws.hidden[id] = frame
        if Geometry.isOutOfSight(frame, monitors: monitors) { return true }
        if registry.isFloating(id), floatFrames[id] == nil { floatFrames[id] = frame }
        Log.logger.debug("hide \(id)")
        let covered = screens.screens.filter { fullscreenDisplays.contains($0.displayID) }.map(screens.frameAX(of:))
        let spot = Geometry.hidingSpot(for: frame.size, home: screens.frameAX(of: home), monitors: monitors, avoiding: covered)
        ws.hidden[id] = CGRect(origin: spot, size: frame.size)
        place(id, at: CGRect(origin: spot, size: frame.size), from: frame)
        return true
    }

    /// `display`, or another one while a fullscreen window takes it up: a window moved there would
    /// end up on the fullscreen window's desktop.
    private func uncovered(_ display: DisplayID) -> DisplayID {
        guard fullscreenDisplays.contains(display) else { return display }
        return screens.displayIDs.first { !fullscreenDisplays.contains($0) } ?? display
    }

    /// Put a floating window where it was last seen, or in the middle of its monitor if that
    /// place is gone.
    func placeFloat(_ id: WinID) {
        guard let window = registry.window(for: id), let now = window.frame,
              let display = ws.floatHome[id].flatMap({ trees[$0]?.display }) else { return }
        ws.hidden.removeValue(forKey: id)
        let target = onScreen(floatFrames[id] ?? now, display: display)
        floatFrames[id] = target
        place(id, at: target, from: now)
    }

    /// `frame`, or the same size centered on `display` if it isn't really on it.
    private func onScreen(_ frame: CGRect, display: DisplayID) -> CGRect {
        guard let screen = screens.screen(for: display) else { return frame }
        let part = screens.frameAX(of: screen).intersection(frame)
        if !part.isNull, part.width >= min(60, frame.width), part.height >= min(40, frame.height),
           screens.displayForAXRect(frame) == display { return frame }
        let area = screens.tilingAreaAX(for: screen, outerGap: 0)
        return CGRect(x: max(area.minX, area.midX - frame.width / 2).rounded(),
                      y: max(area.minY, area.midY - frame.height / 2).rounded(),
                      width: frame.width, height: frame.height)
    }

    /// Put every hidden window back on screen before briarWM quits.
    func showAllWindows() {
        stopFollowing()
        guard ownWorkspaces, let main = screens.screens.first else { return }
        // Minimized ones too, and those on another macOS desktop.
        for id in registry.allIDs {
            guard let window = registry.window(for: id), let frame = window.frame,
                  Geometry.isOutOfSight(frame, monitors: screens.framesAX) else { continue }
            let display = homeWorkspace(of: id).flatMap { trees[$0]?.display } ?? main.displayID
            let target = onScreen(floatFrames[id] ?? desiredFrames[id] ?? frame, display: uncovered(display))
            Tiler.move(window, from: frame, to: target)
        }
        ws.hidden.removeAll()
    }

    // MARK: - Floating windows

    /// Every change to or from floating goes through here, because a floating window has to be
    /// remembered by hand: where it is, and which workspace it's on. Without `home`, where it is
    /// decides that.
    func setFloating(_ id: WinID, _ on: Bool, home: SpaceID? = nil) {
        registry.setFloating(id, on)
        guard on else {
            floatFrames.removeValue(forKey: id)
            ws.floatHome.removeValue(forKey: id)
            return
        }
        if let home, ownWorkspaces {
            if trees[home] == nil { openWorkspace(home, on: displayForID(id) ?? focusedDisplay()) }
            ws.floatHome[id] = home
            if ws.hidden[id] == nil { floatFrames[id] = registry.window(for: id)?.frame }
        } else {
            noteFloat(id)
        }
    }

    /// Remember where a floating window is now. Dragging it to another monitor moves it to the
    /// workspace showing there.
    func noteFloat(_ id: WinID) {
        guard ws.hidden[id] == nil else { return }
        let frame = registry.window(for: id)?.frame
        floatFrames[id] = frame
        guard ownWorkspaces, !ws.pinned.contains(id), let frame else { return }
        // One that belongs to a workspace that isn't showing is about to be hidden.
        if let home = ws.floatHome[id], !isShowing(home) { return }
        if let space = screens.displayForAXRect(frame).flatMap({ activeSpace[$0] }) { ws.floatHome[id] = space }
    }

    /// Bring floating windows to the monitor their workspace is on. macOS moves them elsewhere
    /// when monitors change, and one coming out of the Dock appears wherever it was before.
    /// (`retile` sees to the tiles.)
    func returnFloats() {
        for id in registry.floating where !registry.isAway(id) && ws.hidden[id] == nil {
            guard let home = ws.floatHome[id], isShowing(home), !isCovered(home), let window = registry.window(for: id),
                  displayForWindow(window) != trees[home]?.display else { continue }
            placeFloat(id)
        }
    }

    private func noteVisibleFloats() {
        for id in registry.floating where !registry.isAway(id) { noteFloat(id) }
    }

    // MARK: - macOS desktops

    /// Notice windows that are on a macOS desktop you can't see, or in fullscreen on their own.
    /// They keep their place until they are back.
    func sendAwayUnseen(only pid: pid_t? = nil, dirty: inout Set<SpaceID>) {
        guard spaces.isAvailable else { return }
        let layout = spaces.displayLayout()
        for id in registry.allIDs where !registry.isAway(id) && (pid == nil || registry.window(for: id)?.pid == pid) {
            guard let reason = whereabouts(of: id, in: layout), let tree = sendAway(id, reason) else { continue }
            dirty.insert(tree.space)
        }
    }

    /// Why a window can't be seen, going by its macOS desktop. nil if it can.
    func whereabouts(of id: WinID, in layout: [DisplaySpaces]) -> AwayReason? {
        guard let wid = serverID(of: id), case let on = spaces.spaceIDs(for: wid), on.count == 1 else { return nil }
        for entry in layout {
            guard let desktop = entry.spaces.first(where: { $0.id == on[0] }) else { continue }
            // We may have parked it on another monitor. What that one shows says nothing about it.
            if ws.hidden[id] != nil, homeWorkspace(of: id).flatMap({ trees[$0]?.display }) != entry.displayID { return nil }
            if desktop.type == SpaceInfo.fullscreenType { return .fullscreen }
            // Behind a fullscreen window the desktop hasn't gone anywhere.
            let present = entry.currentIsUserSpace ? entry.currentSpace : ws.desktops[entry.displayUUID]
            return present == nil || present == desktop.id ? nil : .otherDesktop
        }
        return nil
    }

    // MARK: - Across a restart

    func workspaceSnapshot() -> WorkspaceSnapshot {
        let places = trees.keys.sorted().map {
            WorkspaceSnapshot.Place(space: $0, monitor: ws.monitor[$0] ?? "", showing: isShowing($0))
        }
        let floats = registry.floating.compactMap { id -> WorkspaceSnapshot.Float? in
            guard let home = ws.floatHome[id], let wid = serverID(of: id) else { return nil }
            return .init(window: wid, space: home, frame: floatFrames[id])
        }
        return WorkspaceSnapshot(places: places, floats: floats.sorted { $0.window < $1.window }, current: ws.current)
    }

    /// Set up the saved workspaces before any window is adopted, so each one is sent straight
    /// to its own.
    func restoreWorkspaces(_ saved: WorkspaceSnapshot) {
        guard registry.allIDs.isEmpty, let main = screens.screens.first else { return }
        trees = [:]
        activeSpace = [:]
        ws = WorkspaceState()
        for place in saved.places where Self.workspaceNumber(place.space) != nil {
            ensureTree(space: place.space, display: main.displayID)
            ws.monitor[place.space] = place.monitor
            if place.showing { ws.shown[place.monitor] = [place.space] }
        }
        for tree in pendingRestore.values {
            for window in tree.root?.windows ?? [] { ws.savedHome[window] = tree.space }
        }
        for float in saved.floats {
            ws.savedHome[float.window] = float.space
            ws.savedFrames[float.window] = float.frame
        }
        arrangeWorkspaces()
        if let current = saved.current, isShowing(current) { lastFocusedDisplay = trees[current]?.display }
    }

    // MARK: - Menu bar

    /// The number of the workspace in use. nil with macOS desktops.
    var currentWorkspaceNumber: Int? { ownWorkspaces ? ws.current.flatMap(Self.workspaceNumber) : nil }

    /// The workspaces in use, for the menu.
    func workspaceList() -> [WorkspaceEntry] {
        guard ownWorkspaces else { return [] }
        return trees.keys.compactMap { space in
            guard let n = Self.workspaceNumber(space) else { return nil }
            let pids = Set(registry.allIDs.filter { homeWorkspace(of: $0) == space }.compactMap { registry.window(for: $0)?.pid })
            let names = pids.compactMap { NSRunningApplication(processIdentifier: $0)?.localizedName }
            return WorkspaceEntry(number: n, showing: isShowing(space), apps: names.sorted())
        }.sorted { $0.number < $1.number }
    }
}

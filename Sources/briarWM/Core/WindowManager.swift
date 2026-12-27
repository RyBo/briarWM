import AppKit
import ApplicationServices

/// The orchestrator: owns one BSP tree per macOS Space (desktop), tracks windows/apps,
/// responds to AX events and hotkey-driven commands, and re-tiles. Everything runs on
/// the main thread, so no locking is needed.
///
/// The implementation is split across extension files by concern — `+Tabs` (native-tab
/// adoption), `+Focus` (what has focus and who gets it next), `+Commands` (everything the
/// CommandRouter dispatches), `+Spaces` (desktop reconciliation and display reconfiguration),
/// `+Workspaces` (briarWM's own workspaces). One class, one shared state block below;
/// members are `internal` rather than `private` where an extension file needs them.
final class WindowManager: AXEventSink {
    /// Mutated only by `reload()` (in +Commands); everything else reads.
    private(set) var config: Config
    /// The gaps as loaded from the config file — what `gaps reset` restores after
    /// runtime `gaps inner/outer ±N` tweaks.
    private(set) var baseGaps: Gaps
    /// The config `auto_split` token as a typed enum — the single conversion point shared
    /// by every `BSPTree.insert` call site. `internal` so the +Commands/+Spaces extensions
    /// can read it. Falls back to `.longerEdge` for an unrecognized token (already flagged
    /// by `ConfigValidator`).
    var autoSplit: AutoSplit { AutoSplit(token: config.layout.autoSplit) ?? .longerEdge }
    let screens: ScreenManager
    let spaces: SpacesManager
    /// Whether briarWM runs its own workspaces or follows macOS desktops. Fixed at launch.
    let ownWorkspaces: Bool
    var ws = WorkspaceState()
    let registry = WindowRegistry()
    let hotkeys = HotkeyManager()
    /// The app macOS is sending keystrokes to. Replaced in tests.
    var frontmostPID: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    /// The time, and "do this in N seconds" (returns a way to call it off). Replaced in tests.
    var now: () -> Date = Date.init
    var after: (TimeInterval, @escaping () -> Void) -> () -> Void = { delay, action in
        let timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in action() }
        return { timer.invalidate() }
    }
    /// Where the pointer is, in Cocoa coordinates. Replaced in tests.
    var mouseLocation: () -> CGPoint = { NSEvent.mouseLocation }

    var apps: [pid_t: AXApplication] = [:]
    /// One tree per Space. A Space belongs to exactly one display, so its `SpaceID` is a
    /// unique key; the tree also carries its `display` for geometry. When Space queries
    /// are unavailable, a per-display pseudo-Space (`pseudoSpace`) reproduces the old
    /// one-tree-per-display behavior.
    var trees: [SpaceID: BSPTree] = [:]
    /// Trees whose display vanished (monitor slept / unplugged / undocked). Their structure
    /// is preserved here — out of `trees`, so they never retile — and restored when the
    /// display returns (`settle()`). Their windows, which macOS relocates to a surviving
    /// display, are left untiled until then. This trades dormant windows during the outage for
    /// a faithful layout restore on reconnect, instead of destroying the layout on every blip.
    var parkedTrees: [BSPTree] = []
    /// The currently-visible Space on each display. Only trees whose Space is active
    /// have their frames applied to real windows.
    var activeSpace: [DisplayID: SpaceID] = [:]
    /// The previously-visible user desktop per display — the `workspace back_and_forth`
    /// target. Recorded by `refreshActiveSpaces` whenever the active Space changes,
    /// so switches made outside briarWM (Ctrl+arrows, Mission Control) count too.
    var lastSpace: [DisplayID: SpaceID] = [:]
    var desiredFrames: [WinID: CGRect] = [:]
    /// Windows seen on multiple Spaces once. Floating a window as "sticky" needs two
    /// consecutive observations — one transient multi-Space read (mid-animation, Mission
    /// Control) must not permanently pull a tiled window out of its tree.
    var stickyOnce: Set<WinID> = []
    /// Frames read once at the start of a `reconcileSpaces` pass, so tab dedup, tab
    /// matching, and frame application don't each re-read the same windows over AX
    /// (single-threaded, same tick — nothing moves between the snapshot and the writes
    /// at the end of the pass). nil outside a pass: every other retile path (commands,
    /// drag snap-back) must read live frames or snap-back breaks.
    var passFrames: [WinID: CGRect]?
    /// The on-screen window-server ids backing tab disambiguation: a settled native-tab group
    /// shows one member at a time, while independent same-app windows that merely share a
    /// frame (e.g. Ghostty opens new windows at the previous window's exact frame) are both
    /// on-screen at once. `reconcileApp` self-populates this when it's nil; batch passes
    /// (`reconcileSpaces`, the poll's snapshot seed) hold one capture around their whole loop
    /// instead. nil (window list unavailable) → tab decisions degrade to frame-only, the old
    /// behavior.
    var passOnscreen: [CGWindowID: CGRect]?
    /// The window-server fingerprint from the last poll tick — `pollReconcile()` skips
    /// the full sweep when it hasn't changed.
    var lastPollSnapshot: WindowServerSnapshot?
    /// Trailing-debounce timer for layout persistence (see WindowManager+Persistence). Coalesces
    /// a reflow's retile storm into one disk write; `internal` so the extension can drive it.
    var layoutSaveTimer: Timer?
    /// Owns the "can I trust the window server right now?" decision across sleep/wake. Its
    /// three states — active (normal), suspended (displays asleep, all liveness signals lie),
    /// settling (post-wake, run the non-destructive pass but hold reap/rehome/float until
    /// windows read alive again) — replace the old `reconcileSuspended` flag and
    /// `pendingMassReap` set. Driven by the sleep/wake notifications and the census in
    /// `reapDeadWindows`; see `ReconcileGate`.
    var gate = ReconcileGate()
    /// Set while monitors are coming and going. See `settleSoon()`.
    var settling: (since: Date, cancel: () -> Void)?
    /// The frame last written to a window that then ended up somewhere else, and where that was.
    /// Some apps refuse small sizes, and asking them again on every pass changes nothing.
    var refusals: [WinID: (asked: CGRect, got: CGRect?)] = [:]
    /// Saved desktop shapes not yet applied (see WindowManager+Persistence): a hidden desktop's
    /// windows can't be resolved to their Space at startup, so its restore waits here until the
    /// reconcile pass surfaces them. Keyed by Space; entries drop when the desktop is first
    /// user-visible or at `pendingRestoreExpiry`.
    var pendingRestore: [SpaceID: TreeSnapshot] = [:]
    var pendingRestoreExpiry: Date?
    /// Windows that were floating before a restart, so floating one by hand outlives it.
    var savedFloats: Set<WindowServerID> = []

    var keymap: Keymap
    var currentMode = Keymap.defaultMode
    var focusedID: WinID?
    /// The display the user last worked on. Outlives `focusedID`, which goes nil on an empty
    /// desktop, so commands and focus recovery stay on that monitor instead of picking another.
    var lastFocusedDisplay: DisplayID?
    /// Displays showing a native-fullscreen Space. `activeSpace` keeps the desktop behind it, so
    /// this is what stops that hidden desktop from counting as visible.
    var fullscreenDisplays: Set<DisplayID> = []
    /// Set until macOS has carried out our last focus change. See `FocusFlight`.
    var focusInFlight: FocusFlight?
    /// Focus changes we asked for and then replaced with another. macOS may still get to them.
    var overtaken: [(id: WinID?, until: Date)] = []
    /// Where each floating window was last seen. A closed window can't be asked any more, and
    /// this is how the next tab of a floating tab group is recognised.
    var floatFrames: [WinID: CGRect] = [:]
    var router: CommandRouter!

    /// How far a tiled window may drift from its computed slot before it counts as a user
    /// drag (→ snap back). Kept above `Tiler.applyTolerance` so the notification from our
    /// own frame write landing never looks like a drag.
    private static let snapBackTolerance: CGFloat = 3

    /// Notified when the active mode changes (for the status item). nil = default mode.
    var onModeChanged: ((String?) -> Void)?
    /// Notified when a config reload fails (the error message) or succeeds again (nil),
    /// so the status item can show/clear a persistent error indicator.
    var onConfigError: ((String?) -> Void)?
    /// Hands the focus overlay the focused window's visible Cocoa frame (or nil = hide) and
    /// whether the focus target just changed (→ run the border pulse). See `focusOverlayFrame`.
    var onFocusOverlayUpdate: ((CGRect?, Bool) -> Void)?
    /// Fired after a successful config reload so the overlay picks up new colors/metrics.
    var onConfigReloaded: ((Config) -> Void)?
    /// Hands the bezel HUD a mode change plus the target display's visible Cocoa frame. Fired
    /// from the mutation methods, which know the *resulting* state; see `emitHud`.
    var onHudEvent: ((HudEvent, CGRect) -> Void)?
    /// Takes down a binding-mode bezel that is still showing when the mode ends.
    var onHudDismiss: (() -> Void)?
    /// Deduplicated push of the derived sticky state (zoom / focused float / workspace float)
    /// to the status item, recomputed at the retile funnel so implicit clears are caught.
    var onStickyStateChanged: ((StickyState) -> Void)?
    /// Pushes the number of the workspace in use to the status item.
    var onWorkspaceChanged: ((Int?) -> Void)?
    /// The last sticky state pushed — so `refreshStickyState` only fires on a real change.
    var lastStickyState: StickyState?

    init(config: Config, screens: ScreenManager = ScreenManager(), spaces: SpacesManager = SpacesManager()) {
        self.config = config
        self.screens = screens
        self.spaces = spaces
        self.ownWorkspaces = WorkspaceMode(token: config.workspaces) == .own
        self.baseGaps = config.gaps
        self.keymap = Keymap(config: config)
    }

    /// The only full-config mutation point — used by `reload()` in +Commands
    /// (`private(set)` can't span extension files).
    func replaceConfig(_ newConfig: Config) {
        config = newConfig
        baseGaps = newConfig.gaps
    }

    /// Runtime gaps tweak (`gaps inner +5`): mutates the live config only; `baseGaps`
    /// keeps the file's values for `gaps reset`.
    func replaceGaps(_ gaps: Gaps) { config.gaps = gaps }

    // MARK: - Lifecycle

    func start() {
        router = CommandRouter(manager: self)
        hotkeys.install { [weak self] combo in self?.handleHotkey(combo) }
        refreshActiveSpaces()
        for d in screens.displayIDs { ensureTree(space: activeSpace[d] ?? pseudoSpace(d), display: d) }
        applyKeymap()
        takeOver(apps: NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }.map(\.processIdentifier))
        let tiled = trees.values.reduce(0) { $0 + $1.windowIDs.count }
        Log.logger.info("briarWM started: \(tiled) tiled, \(registry.floating.count) floating, \(screens.displayIDs.count) display(s), \(trees.count) desktop tree(s)")
    }

    /// Adopt the windows that are already open, in the layout they had before a restart.
    func takeOver(apps pids: [pid_t]) {
        loadSavedLayout()
        pids.forEach { addApp(pid: $0) }
        restoreLayout()
        retileAll()
        if ownWorkspaces {
            var dirty: Set<SpaceID> = []
            sendAwayUnseen(dirty: &dirty)
            retile(dirty: dirty)
            dropEmptyWorkspaces()
            noteCurrentWorkspace()
            ws.quietUntil = now().addingTimeInterval(0.4)       // stay here even if it was hidden just now
        }
        if let pid = frontmostPID() { refreshFocus(pid: pid) }
    }

    /// How long the monitors have to stay quiet before briarWM reacts, and the longest it waits
    /// for that.
    static let settleDelay: TimeInterval = 0.75
    static let settleLimit: TimeInterval = 5

    /// A monitor came or went, or the Mac woke up or was unlocked. These arrive in bursts, with
    /// macOS moving desktops and windows between screens the whole time, and laying out after
    /// each one made windows bounce from screen to screen. So hold still until it is quiet and
    /// then do it once.
    func settleSoon(_ reason: String) {
        let since = settling?.since ?? now()
        if settling == nil { Log.logger.info("\(reason): waiting for the displays to settle") }
        settling?.cancel()
        let left = Self.settleLimit - now().timeIntervalSince(since)
        settling = (since, after(max(0, min(Self.settleDelay, left))) { [weak self] in self?.settle() })
    }

    /// Bring everything in line with the screens and desktops as they are now. Idempotent.
    func settle() {
        settling?.cancel()
        settling = nil
        screens.refresh()
        // A dark wake reports in while the panel is still off, and an unlock can be announced
        // before it is done. Stay suspended; a later notification or the poll tries again.
        guard screens.isUsable else {
            displaysWillSleep()
            return
        }
        // Wake lands in settling, not active: destructive reconcile stays held until a census
        // reads windows alive.
        if gate.wake() { Log.logger.info("displays usable — reconcile resumed (settling)") }
        refusals.removeAll()                           // a different screen may well fit
        refreshActiveSpaces()
        parkLostDisplays()
        if ownWorkspaces { returnFloats() }
        reconcileSpaces()
        retileAll()
        notifyFocusOverlay(pulse: false)               // land the overlay on the right screen
        Log.logger.info("settled: \(screens.displayIDs.count) display(s), \(trees.count) desktop tree(s), \(parkedTrees.count) parked")
    }

    /// Displays went to sleep, the screen was locked, or another user switched in. Freeze
    /// reconciliation until `settle()` finds a usable display.
    func displaysWillSleep() {
        if gate.suspend() { Log.logger.info("displays sleeping or locked — reconcile suspended") }
    }

    // MARK: - App tracking

    func addApp(pid: pid_t) {
        guard pid != getpid(), apps[pid] == nil else { return }
        let axApp = AXApplication(pid: pid, sink: self)
        apps[pid] = axApp
        if !axApp.start() { retryStart(axApp, attempt: 1) }
        var dirty: Set<SpaceID> = []
        reconcileApp(pid: pid, dirty: &dirty)   // tab-aware adopt/rebind/skip
        retile(dirty: dirty)
    }

    /// An app that is still launching can refuse to report its events. Without them its windows
    /// would never be tiled, or never let go of.
    private func retryStart(_ app: AXApplication, attempt: Int) {
        guard attempt <= 5 else {
            Log.logger.warning("pid \(app.pid) does not report all its window events")
            return
        }
        _ = after(Double(attempt)) { [weak self] in
            guard let self, self.apps[app.pid] === app else { return }      // quit meanwhile
            if !app.start() { self.retryStart(app, attempt: attempt + 1) }
            guard self.settling == nil, self.gate.allowsReconcile else { return }     // `settle()` looks at every app
            var dirty: Set<SpaceID> = []
            self.reconcileApp(pid: app.pid, dirty: &dirty)
            self.retile(dirty: dirty)
        }
    }

    func removeApp(pid: pid_t) {
        guard let axApp = apps[pid] else { return }
        axApp.stop()
        apps.removeValue(forKey: pid)
        // Everything it had, wherever it is: tiled, floating, minimized, or on a parked desktop.
        let lost = registry.allIDs.filter { registry.window(for: $0)?.pid == pid }
        let heirs = focusedID.flatMap { lost.contains($0) ? desk(of: $0) : nil }
        var changed: Set<SpaceID> = []
        for id in lost {
            if let tree = forget(id) { changed.insert(tree.space) }
        }
        retile(dirty: changed)                                     // only active trees apply frames
        if let heirs { handOffFocus(from: pid, in: heirs) }
    }

    /// Cmd+H. The windows are gone from the screen, so close the gaps they leave.
    func appHidden(pid: pid_t) {
        guard config.layout.reflowOnMinimize else { return }
        let ids = registry.allIDs.filter { registry.window(for: $0)?.pid == pid && !registry.isAway($0) }
        let heirs = focusedID.flatMap { ids.contains($0) ? desk(of: $0) : nil }
        var dirty: Set<SpaceID> = []
        for id in ids { if let tree = sendAway(id, .hiddenApp) { dirty.insert(tree.space) } }
        retile(dirty: dirty)
        if let heirs { handOffFocus(from: pid, in: heirs) }
        notifyFocusOverlay(pulse: false)
    }

    func appShown(pid: pid_t) {
        var dirty: Set<SpaceID> = []
        for (id, reason) in registry.away where reason == .hiddenApp && registry.window(for: id)?.pid == pid {
            bringBack(id, focus: false, dirty: &dirty)
        }
        retile(dirty: dirty)
    }

    // MARK: - Window adoption / filtering

    func considerWindow(_ element: AXUIElement, pid: pid_t, retile doRetile: Bool, focus: Bool = false) {
        guard registry.id(for: element) == nil else { return }
        let window = AXWindow(element: element, pid: pid)
        let tileable = isTileable(window)
        guard tileable || isDialog(window) else { return }
        let id = registry.register(window)
        if !tileable { registry.setUntileable(id) }

        if !tileable || shouldFloat(window, pid: pid) {
            let wid = ownWorkspaces ? serverID(of: id) : nil
            setFloating(id, true, home: wid.flatMap { ws.savedHome.removeValue(forKey: $0) })
            // After a crash it is still where it was hidden.
            if let saved = wid.flatMap({ ws.savedFrames.removeValue(forKey: $0) }),
               floatFrames[id].map({ Geometry.isOutOfSight($0, monitors: screens.framesAX) }) ?? true { floatFrames[id] = saved }
            Log.logger.debug("float \(id) \(window.title ?? "?")")
            if ownWorkspaces, isVisible(id) { placeFloat(id) }      // the app may have opened it out of sight
        } else {
            insertManaged(id: id, window: window, retile: false, focus: focus)
        }
        // At startup, an app can have been hidden with Cmd+H. Its tiles wait like any others.
        if config.layout.reflowOnMinimize, apps[pid]?.isHidden == true { sendAway(id, .hiddenApp) }
        if doRetile, let tree = treeHolding(id) { retile(tree) }
    }

    /// Insert an already-registered, non-floating window into its current Space's tree and
    /// (optionally) retile. Sticky windows (spanning every desktop) are floated instead.
    /// Shared by `considerWindow` (first adoption) and `windowDeminimized` (restore from minimize).
    private func insertManaged(id: WinID, window: AXWindow, retile doRetile: Bool, focus: Bool) {
        let display = displayForWindow(window)
        let (space, sticky) = resolveSpace(window, display: display)
        if sticky {   // spans every desktop — can't live in a single tree.
            ws.pinned.insert(id)
            setFloating(id, true)
            Log.logger.debug("float (sticky) \(id) \(window.title ?? "?")")
            return
        }
        let tree = trees[space] ?? (ownWorkspaces ? openWorkspace(space, on: display) : ensureTree(space: space, display: display))
        // Back on a different desktop than the one that kept its place.
        for other in allTrees where other !== tree { other.remove(id) }
        let focus = focus && (isActive(tree) || !ownWorkspaces)
        if adoptIntoWorkspaceFloat(id, tree: tree) {   // desktop is in workspace-float mode
            if focus { focusedID = id }
            return
        }
        insert(id, into: tree, fallbackFrame: window.frame)
        if focus { focusedID = id }
        Log.logger.debug("tile \(id) \(window.title ?? "?") on display \(display) space \(space)")
        if doRetile { retile(tree) }
    }

    /// Add `id` to `tree` next to its focused window, following the config's placement rules.
    /// Every single-window insert goes through here so none of them forgets a rule.
    func insert(_ id: WinID, into tree: BSPTree, fallbackFrame: CGRect? = nil) {
        tree.insert(id, focusedFrame: insertionHint(for: tree) ?? fallbackFrame,
                    insertAt: InsertAt(rawValue: config.layout.insertAt) ?? .after,
                    autoSplit: autoSplit, ratio: config.layout.defaultRatio)
    }

    /// A window arriving while `tree` is in workspace-float mode floats too and joins the set
    /// that toggle-off will tile. Returns true when the mode is on (caller skips its normal
    /// insert). Internal, not private: the +Commands/+Spaces extensions call it.
    @discardableResult
    func adoptIntoWorkspaceFloat(_ id: WinID, tree: BSPTree) -> Bool {
        guard tree.workspaceFloat != nil else { return false }
        setFloating(id, true, home: tree.space)
        if ownWorkspaces, isVisible(id) { placeFloat(id) }
        tree.workspaceFloat?.floated.insert(id)
        return true
    }

    func isTileable(_ window: AXWindow) -> Bool {
        guard window.subrole == (kAXStandardWindowSubrole as String) else { return false }
        if window.isMinimized || window.isFullscreen { return false }
        return window.isResizable
    }

    /// A window that can't be tiled but belongs to what you are doing: a dialog, a calculator.
    /// macOS desktops look after these. briarWM's own workspaces have to hide and show them too.
    /// Panels and picture-in-picture are neither, and stay on screen.
    func isDialog(_ window: AXWindow) -> Bool {
        guard ownWorkspaces, let kind = window.subrole,
              kind == (kAXStandardWindowSubrole as String) || kind == (kAXDialogSubrole as String) else { return false }
        return !window.isMinimized && !window.isFullscreen
    }

    private func shouldFloat(_ window: AXWindow, pid: pid_t) -> Bool {
        if !savedFloats.isEmpty, let wid = spaces.cgWindowID(for: window.element), savedFloats.remove(wid) != nil { return true }
        let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        let title = window.title
        if let bundleID, config.floating.bundleIds.contains(bundleID) { return true }
        for rule in config.rules where rule.match.matches(bundleID: bundleID, title: title) {
            if let f = rule.floating { return f }
        }
        if let title {
            for pattern in config.floating.titleRegex where title.range(of: pattern, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    // MARK: - Trees / displays

    @discardableResult
    func ensureTree(space: SpaceID, display: DisplayID) -> BSPTree {
        if let tree = trees[space] { return tree }
        let tree = BSPTree(display: display, space: space)
        trees[space] = tree
        return tree
    }

    /// Active trees only — what window *commands* (focus/move/resize) operate on. A parked
    /// tree's windows are dormant and must not be command targets.
    func treeContaining(_ id: WinID) -> BSPTree? { trees.values.first { $0.contains(id) } }

    /// Active *and* parked trees — for lifecycle cleanup (app quit, window destroyed), which
    /// must reach a window wherever it lives so closed windows don't leak from a parked tree.
    var allTrees: [BSPTree] { Array(trees.values) + parkedTrees }
    /// The tree with a leaf for `id`, even if the window is away.
    func treeHolding(_ id: WinID) -> BSPTree? { allTrees.first { $0.holds(id) } }
    /// The tree whose windows are the neighbours of `id`: its own, or for a float that of its
    /// workspace. With macOS desktops nothing records where a float belongs.
    private func desk(of id: WinID) -> BSPTree? { treeHolding(id) ?? ws.floatHome[id].flatMap { trees[$0] } }

    /// Remove every trace of a managed window: its leaf (in `tree`, or wherever it lives,
    /// parked trees included), registry entry, desired frame, and any parked tree the removal
    /// emptied. Returns the tree it was removed from so callers can retile. `newFocus`
    /// overrides the fallback focus (the tree's remembered one).
    /// Not for a window that is only out of sight, see `sendAway`.
    @discardableResult
    func forget(_ id: WinID, newFocus: WinID? = nil) -> BSPTree? {
        let tree = treeHolding(id)
        tree?.remove(id)
        clearSlotBookkeeping(id, newFocus: newFocus ?? tree?.focused)
        registry.unregister(id)
        floatFrames.removeValue(forKey: id)
        ws.floatHome.removeValue(forKey: id)
        ws.pinned.remove(id)
        pruneEmptyParkedTrees()
        return tree
    }

    /// Remove `id` from `tree` to put it somewhere else, repointing focus to the tree's
    /// remembered window (or `newFocus`) when `id` was focused.
    func detach(_ id: WinID, from tree: BSPTree, newFocus: WinID? = nil) {
        tree.remove(id)
        clearSlotBookkeeping(id, newFocus: newFocus ?? tree.focused)
    }

    /// Drop what is remembered about `id`'s slot, and move focus to `newFocus` if it had it.
    func clearSlotBookkeeping(_ id: WinID, newFocus: WinID?) {
        desiredFrames.removeValue(forKey: id)
        refusals.removeValue(forKey: id)
        ws.hidden.removeValue(forKey: id)
        stickyOnce.remove(id)
        if focusedID == id { focusedID = newFocus }
    }

    /// `id` is still open but out of sight. Its tile keeps its place in the tree and takes up
    /// no room. Returns that tree for the caller to retile.
    @discardableResult
    func sendAway(_ id: WinID, _ reason: AwayReason) -> BSPTree? {
        registry.setAway(id, reason)
        let tree = treeHolding(id)
        tree?.sendAway(id)
        clearSlotBookkeeping(id, newFocus: tree?.focused)
        Log.logger.debug("away (\(reason)) \(id)")
        return tree
    }

    /// An away window is visible again: put it back where it was.
    func bringBack(_ id: WinID, focus: Bool, dirty: inout Set<SpaceID>) {
        // There can be more than one reason, such as an app hidden on a desktop that isn't showing.
        let another = reasonAway(id)
        registry.setAway(id, another)
        if another != nil { return }
        guard let window = registry.window(for: id) else { return }
        Log.logger.debug("back \(id)")
        if registry.isFloating(id) {
            if ownWorkspaces, isVisible(id) { placeFloat(id) }
            if focus, isVisible(id) { focusedID = id }
            return
        }
        insertManaged(id: id, window: window, retile: false, focus: focus)
        if let tree = treeContaining(id) { dirty.insert(tree.space) }
    }

    // A workspace-float tree is intentionally empty (`root == nil`) but must survive — its
    // saved shape is the only record of the layout to restore on toggle-off.
    private func pruneEmptyParkedTrees() { parkedTrees.removeAll { $0.isEmpty && $0.workspaceFloat == nil } }

    /// Per-display pseudo-Space used when Space queries are unavailable: stable, unique,
    /// and always treated as active → identical to the old one-tree-per-display behavior.
    /// The high bit keeps it apart from real Spaces, which are numbered from 1 like displays.
    func pseudoSpace(_ display: DisplayID) -> SpaceID { 1 << 62 | SpaceID(display) }

    func isActive(_ tree: BSPTree) -> Bool {
        activeSpace[tree.display] == tree.space && !fullscreenDisplays.contains(tree.display)
    }

    /// Every non-floating window on a visible desktop, paired with its tree — what tab
    /// reconciliation and focus/move targeting iterate.
    func visibleTiledWindows() -> [(tree: BSPTree, id: WinID)] {
        var out: [(tree: BSPTree, id: WinID)] = []
        for tree in trees.values where isActive(tree) {
            for id in tree.windowIDs where !registry.isFloating(id) { out.append((tree, id)) }
        }
        return out
    }

    /// Desired frames restricted to windows on the visible desktops — the only windows
    /// that should be focus/move targets.
    ///
    /// A zoomed window reports its slot in the layout. Its desired frame is the whole screen,
    /// whose center says nothing about which neighbour is to its left.
    func visibleFrames(on display: DisplayID? = nil) -> [WinID: CGRect] {
        var out: [WinID: CGRect] = [:]
        for (tree, id) in visibleTiledWindows() where display == nil || tree.display == display {
            if let f = id == tree.zoomed ? computedFrames(for: tree)?[id] : desiredFrames[id] { out[id] = f }
        }
        return out
    }

    /// `tree`'s layout on its display, before any zoom override. nil if the display is gone.
    private func computedFrames(for tree: BSPTree) -> [WinID: CGRect]? {
        guard let screen = screens.screen(for: tree.display) else { return nil }
        let area = screens.tilingAreaAX(for: screen, outerGap: config.gaps.outer)
        return LayoutEngine.computeFrames(root: tree.visibleRoot, area: area, innerGap: config.gaps.inner)
    }

    /// A window's on-screen frame: the pass snapshot when one is active (and holds the
    /// window), otherwise a live AX read.
    func currentFrame(_ id: WinID) -> CGRect? {
        passFrames?[id] ?? registry.window(for: id)?.frame
    }

    func displayForWindow(_ window: AXWindow) -> DisplayID {
        if let frame = window.frame, let display = screens.displayForAXRect(frame) { return display }
        return screens.displayIDs.first ?? 0
    }

    func displayForID(_ id: WinID) -> DisplayID? {
        if let tree = treeContaining(id) { return tree.display }              // authoritative for tiled
        if let frame = registry.window(for: id)?.frame { return screens.displayForAXRect(frame) }
        return nil
    }

    /// The display the user is working on: the focused window's, else the last one that had
    /// focus, else the first (id 0 if none). The target for desktop-switch commands.
    func focusedDisplay() -> DisplayID {
        focusedID.flatMap { treeContaining($0)?.display } ?? lastFocusedDisplay ?? screens.displayIDs.first ?? 0
    }

    /// The desktop the user is working on, which is where a new window belongs. It may well be
    /// empty.
    private func workingTree() -> BSPTree? {
        if let fid = focusedID, let tree = treeContaining(fid), isActive(tree) { return tree }
        guard let tree = activeSpace[focusedDisplay()].flatMap({ trees[$0] }), isActive(tree) else { return nil }
        return tree
    }

    /// The frame to seed a newly-inserted leaf's split from: the tree's focused window's
    /// desired frame, if any. nil when the tree is empty or its focus has no recorded frame —
    /// the caller supplies a fallback (the window's own frame) or lets `BSPTree.insert` pick.
    func insertionHint(for tree: BSPTree) -> CGRect? { tree.focused.flatMap { desiredFrames[$0] } }

    // MARK: - Tiling

    func retileAll() { trees.values.forEach { retile($0) } }

    /// Retile just the Spaces a change dirtied. Skips any that have no tree.
    func retile(dirty: Set<SpaceID>) {
        for s in dirty { if let t = trees[s] { retile(t) } }
        syncVisibility()                     // a window may have joined a workspace that isn't showing
    }

    /// Retile the given Spaces plus every visible one — the visible pass applies frames
    /// that were only computed while their desktop was hidden (e.g. a window that
    /// arrived off-screen).
    func retileDirtyAndVisible(_ dirty: Set<SpaceID>) {
        var toRetile = dirty
        for tree in trees.values where isActive(tree) { toRetile.insert(tree.space) }
        toRetile.forEach { if let t = trees[$0] { retile(t) } }
    }

    /// Recompute `tree`'s frames and record them. Apply them to real windows only when
    /// the tree's Space is currently visible (`isActive`) — or `force`d, used to pre-size
    /// a destination desktop after a move. This is the core per-Space invariant: AX
    /// `setFrame` never touches windows on a hidden desktop.
    func retile(_ tree: BSPTree, force: Bool = false) {
        scheduleLayoutSave()   // BEFORE the guard: parked-tree mutations must still schedule a save
        guard let screen = screens.screen(for: tree.display) else { return }
        let area = screens.tilingAreaAX(for: screen, outerGap: config.gaps.outer)
        var frames = LayoutEngine.computeFrames(root: tree.visibleRoot, area: area, innerGap: config.gaps.inner)
        if let z = tree.zoomed { frames[z] = area }   // fullscreen override
        for (id, rect) in frames { desiredFrames[id] = rect }
        // Mid-reconnect the frames are for a screen arrangement that is about to change. Writing
        // them would push windows around while macOS is moving them too.
        guard isActive(tree) || force, settling == nil, gate.allowsReconcile else { return }
        apply(frames)
        // Only while it has focus, so a float the user opened over it isn't buried.
        if let z = tree.zoomed, z == focusedID { registry.window(for: z)?.raise() }
        // Keep the halo tracking the focused window's new slot on resize/move/reflow.
        if let fid = focusedID, tree.contains(fid) { notifyFocusOverlay(pulse: false) }
        refreshStickyState()   // catch implicit clears (zoom removed, workspace-float toggled) too
    }

    /// Move live windows to `frames`, leaving alone the ones already there and the ones that
    /// have shown they won't go.
    private func apply(_ frames: [WinID: CGRect]) {
        for (id, target) in frames { place(id, at: target, from: currentFrame(id)) }
    }

    func place(_ id: WinID, at target: CGRect, from current: CGRect?) {
        guard let window = registry.window(for: id) else { return }
        if let current {
            if rectsApproxEqual(current, target) {
                refusals.removeValue(forKey: id)
                return
            }
            if let last = refusals[id], last.asked == target {
                if last.got == current { return }
                refusals[id] = (target, current)
            } else {
                refusals[id] = (target, nil)
            }
        }
        Tiler.move(window, from: current, to: target)
    }

    // MARK: - AXEventSink

    func windowCreated(_ element: AXUIElement, pid: pid_t) {
        // Capture before the reconcile: which leaves already existed (a rebind reuses an old
        // id and must not relocate) and where the user is working — a focus event during
        // adoption can already have moved `focusedID` onto the new window.
        let before = Set(registry.allIDs)
        let anchor = workingTree()
        let remembered = trees.mapValues(\.focused)
        var dirty: Set<SpaceID> = []
        reconcileApp(pid: pid, dirty: &dirty)   // adopt OR rebind OR ignore
        relocateFreshWindow(element, pid: pid, bornBefore: before, anchor: anchor)
        if frontmostPID() == pid {
            if let id = registry.id(for: element) { setFocused(id) }    // nil ⇒ ignored background tab
        } else {
            // An app in the background opened a window. It gets a tile, but the next window
            // still belongs beside the one the user is in.
            for (space, id) in remembered { if let id, let t = trees[space], t.contains(id) { t.focused = id } }
        }
        retile(dirty: dirty)
    }

    /// A new window can be *born* on a different display's desktop than the one the user is
    /// working on (macOS cascades new windows relative to the app's last window, which may sit
    /// on another monitor). i3 semantics: a new window opens on the focused workspace — so move
    /// a freshly adopted window from the tree it was born into onto `anchor` and retile both;
    /// applying the new frame carries it to the anchor's display. Only genuinely new leaves
    /// move: rebound tabs (old WinID) and floating/sticky windows stay put.
    private func relocateFreshWindow(_ element: AXUIElement, pid: pid_t,
                                     bornBefore: Set<WinID>, anchor: BSPTree?) {
        guard config.layout.newWindowFollowsFocus,
              let id = registry.id(for: element), !bornBefore.contains(id),
              !registry.isFloating(id),
              let anchor, isActive(anchor),
              let src = treeContaining(id), src !== anchor,
              // Only user-driven creation relocates — a background app's window stays put.
              frontmostPID() == pid,
              // On a macOS desktop that floats, windows stay where macOS opened them.
              ownWorkspaces || anchor.workspaceFloat == nil else { return }
        detach(id, from: src)
        if !adoptIntoWorkspaceFloat(id, tree: anchor) { insert(id, into: anchor) }
        retile(src)
        retile(anchor)
        Log.logger.debug("relocate new window \(id) to focused workspace (display \(anchor.display) space \(anchor.space))")
    }

    func windowDestroyed(_ element: AXUIElement, pid: pid_t) {
        guard let id = registry.id(for: element) else { return }   // misdirected destroy → poll reap handles it
        let wasFocused = focusedID == id
        // A native tab close where a sibling is promoted to front: keep the tile (or the
        // float), show the sibling (rebind) instead of collapsing the layout.
        if ws.hidden[id] != nil || (treeContaining(id).map(isActive) ?? registry.isFloating(id)),
           let promoted = promotedTabSibling(forClosing: id, pid: pid) {
            registry.rebind(id, to: promoted, pid: pid)
            apps[pid]?.observe(window: promoted)
            if wasFocused { setFocused(id) }
            Log.logger.debug("tab close rebind \(id) → promoted sibling")
            if let tree = treeContaining(id) { retile(tree) }
            return
        }
        let heirs = desk(of: id)
        if let tree = forget(id) { retile(tree) }      // no-op if parked (its monitor is asleep)
        if wasFocused, let heirs { handOffFocus(from: pid, in: heirs) }
        notifyFocusOverlay(pulse: false)               // hide/reposition after focus fell away
    }

    /// A window was minimized: close the gap (gated by `reflow_on_minimize`).
    func windowMinimized(_ element: AXUIElement, pid: pid_t) {
        guard let id = registry.id(for: element), !registry.isAway(id) else { return }
        guard config.layout.reflowOnMinimize || registry.isFloating(id) else { return }
        let wasFocused = focusedID == id
        let heirs = desk(of: id)
        if let tree = sendAway(id, .minimized) { retile(tree) }
        if wasFocused, let heirs { handOffFocus(from: pid, in: heirs) }
        notifyFocusOverlay(pulse: false)   // retile's notify doesn't fire if the tree isn't active
    }

    /// A window was un-minimized: give it back its place. A window we never managed (created
    /// minimized) hits the `id == nil` branch and is adopted fresh.
    func windowDeminimized(_ element: AXUIElement, pid: pid_t) {
        if let id = registry.id(for: element) {
            guard registry.isAway(id) else { return }
            var dirty: Set<SpaceID> = []
            bringBack(id, focus: true, dirty: &dirty)
            retile(dirty: dirty)
        } else {
            considerWindow(element, pid: pid, retile: true, focus: true)
        }
        // If its workspace isn't showing, the user just asked for it.
        if ownWorkspaces, let id = registry.id(for: element), !isVisible(id), let home = homeWorkspace(of: id) {
            showWorkspace(home, focusing: id)
        }
    }

    func focusChanged(pid: pid_t) { appActivated(pid: pid) }

    /// macOS says another app came to the front. Check that app for windows and tabs that went
    /// unnoticed. The poll looks after the others, and asking every app here made each Cmd+Tab
    /// as expensive as a full pass.
    func appCameToFront(pid: pid_t, isRegular: Bool) {
        if pid == getpid() { return keyboardIsOurs() }
        // A menu-bar app that opened a real window was not worth tracking when it launched.
        if apps[pid] == nil, isRegular { addApp(pid: pid) }
        if config.layout.spacePollInterval > 0 { reconcile(app: pid) } else { reconcileSpaces() }
        appActivated(pid: pid)
    }

    /// The app in front, or its focused window, changed. Apps in the background report focus
    /// changes too, and following those would aim the next command at a window the user isn't in.
    func appActivated(pid: pid_t) {
        guard frontmostPID() == pid else { return }
        refreshFocus(pid: pid)
    }

    /// Update the focus cache from an app's AX-focused window. Fast path (cache-only, no CG
    /// call) when that window is already managed. When it isn't — a switch to a background tab
    /// — reconcile the app first so the tab group's leaf rebinds to the now-front element, then
    /// read the id back. Never steals OS focus.
    func refreshFocus(pid: pid_t) {
        guard let focused = apps[pid]?.focusedWindow() else {
            noteClickOnEmptyDesktop()
            return
        }
        if let id = registry.id(for: focused) {
            guard let whose = whoseFocusChange(id) else { return }
            // On another macOS desktop: macOS is about to switch to it, and that repairs the focus.
            if isVisible(id) { setFocused(id) } else if ownWorkspaces { followFocus(to: id, late: whose == .ours) }
            return
        }
        guard manageTabs else { return }
        // A switch to a background tab: reconcile so the group's leaf rebinds to the now-front
        // tab, then adopt the resulting focus. AX event order isn't guaranteed — a brand-new
        // window can be adopted here before its `windowCreated` fires — so this path needs the
        // relocation anchor too, captured before the reconcile for the same reasons.
        let before = Set(registry.allIDs)
        let anchor = workingTree()
        var dirty: Set<SpaceID> = []
        reconcileApp(pid: pid, dirty: &dirty)
        relocateFreshWindow(focused, pid: pid, bornBefore: before, anchor: anchor)
        if let id = registry.id(for: focused) {                     // now == the rebound leaf
            if isVisible(id) || !ownWorkspaces { setFocused(id) } else { followFocus(to: id) }
        }
        retile(dirty: dirty)
    }

    /// Clicking the wallpaper makes Finder active without a window. If that monitor's desktop is
    /// empty the user is now working there, so the next window should open on it.
    private func noteClickOnEmptyDesktop() {
        let p = mouseLocation()
        guard let display = screens.screens.first(where: { $0.frame.contains(p) })?.displayID,
              let tree = activeSpace[display].flatMap({ trees[$0] }), isActive(tree), tree.windowIDs.isEmpty,
              tree.workspaceFloat == nil else { return }
        focusedID = nil
        lastFocusedDisplay = display
        notifyFocusOverlay(pulse: false)
    }

    func windowMovedOrResized(_ element: AXUIElement, pid: pid_t) {
        guard let id = registry.id(for: element), settling == nil else { return }
        if ws.hidden[id] != nil {                       // it came out by itself, put it back
            conceal(id)
            return
        }
        // A floating window carries its focus border along as it's dragged/resized — it has no
        // tiled slot to snap back to, so just reposition the overlay when it's the focused one.
        if registry.isFloating(id) {
            noteFloat(id)
            if id == focusedID { notifyFocusOverlay(pulse: false) }
            return
        }
        guard let tree = treeContaining(id), tree.zoomed != id,
              let desired = desiredFrames[id],
              let window = registry.window(for: id),
              let current = window.frame else { return }
        // If a tiled window drifted from its computed slot, the user dragged it: snap back.
        // Unless it is on its way into native fullscreen, where a write fights the animation.
        if !rectsApproxEqual(current, desired, Self.snapBackTolerance), !window.isFullscreen { retile(tree) }
    }
}

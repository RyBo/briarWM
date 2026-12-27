import AppKit
import ApplicationServices

/// The orchestrator: owns one BSP tree per macOS Space (desktop), tracks windows/apps,
/// responds to AX events and hotkey-driven commands, and re-tiles. Everything runs on
/// the main thread, so no locking is needed.
///
/// The implementation is split across extension files by concern — `+Tabs` (native-tab
/// adoption), `+Commands` (everything the CommandRouter dispatches), `+Spaces` (desktop
/// reconciliation and display reconfiguration). One class, one shared state block below;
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
    let screens = ScreenManager()
    let registry = WindowRegistry()
    let hotkeys = HotkeyManager()
    let spaces = SpacesManager()

    var apps: [pid_t: AXApplication] = [:]
    /// One tree per Space. A Space belongs to exactly one display, so its `SpaceID` is a
    /// unique key; the tree also carries its `display` for geometry. When Space queries
    /// are unavailable, a per-display pseudo-Space (`pseudoSpace`) reproduces the old
    /// one-tree-per-display behavior.
    var trees: [SpaceID: BSPTree] = [:]
    /// Trees whose display vanished (monitor slept / unplugged / undocked). Their structure
    /// is preserved here — out of `trees`, so they never retile — and restored when the
    /// display returns (`screensChanged`). Their windows, which macOS relocates to a surviving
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
    var passOnscreen: Set<CGWindowID>?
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
    /// Saved desktop shapes not yet applied (see WindowManager+Persistence): a hidden desktop's
    /// windows can't be resolved to their Space at startup, so its restore waits here until the
    /// reconcile pass surfaces them. Keyed by Space; entries drop when the desktop is first
    /// user-visible or at `pendingRestoreExpiry`.
    var pendingRestore: [SpaceID: TreeSnapshot] = [:]
    var pendingRestoreExpiry: Date?

    var keymap: Keymap
    var currentMode = Keymap.defaultMode
    var focusedID: WinID?
    /// The display the user last worked on. Outlives `focusedID`, which goes nil on an empty
    /// desktop, so commands and focus recovery stay on that monitor instead of picking another.
    var lastFocusedDisplay: DisplayID?
    /// Displays showing a native-fullscreen Space. `activeSpace` keeps the desktop behind it, so
    /// this is what stops that hidden desktop from counting as visible.
    var fullscreenDisplays: Set<DisplayID> = []
    var zoomedID: WinID?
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
    /// The last sticky state pushed — so `refreshStickyState` only fires on a real change.
    private var lastStickyState: StickyState?

    init(config: Config) {
        self.config = config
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
        adoptExistingWindows()
        restoreLayout()
        retileAll()
        let tiled = trees.values.reduce(0) { $0 + $1.windowIDs.count }
        Log.logger.info("briarWM started: \(tiled) tiled, \(registry.floating.count) floating, \(screens.displayIDs.count) display(s), \(trees.count) desktop tree(s)")
    }

    private func adoptExistingWindows() {
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            addApp(pid: app.processIdentifier)
        }
    }

    /// Full re-sync after the machine wakes from sleep or the screen unlocks. Across those
    /// transitions the Space-change / app-activation notifications that normally drive
    /// tiling fire unreliably, and while locked the visible Space is the loginwindow Space
    /// — so re-read the active Spaces, re-home any windows that drifted, and re-apply every
    /// frame. Idempotent; safe to call on each wake/unlock notification.
    func resync() {
        // Lift the sleep suspension only once a display is really on: a dark wake fires
        // didWake while the panel is still off, and reconciling then would trust the same
        // garbage signals the suspension exists to block. A later wake/unlock notification
        // (or the poll's self-heal) retries. Wake lands in settling, not active — destructive
        // reconcile stays held until a census reads windows alive.
        if !gate.allowsReconcile {
            guard screens.anyDisplayAwake else { return }   // dark wake: panel still off
            if gate.wake() { Log.logger.info("displays awake — reconcile resumed (settling)") }
        }
        refreshActiveSpaces()
        reconcileSpaces()
        retileAll()
        Log.logger.info("resync after wake/unlock")
    }

    /// Displays went to sleep (lid close, idle sleep, system sleep). Freeze reconciliation
    /// until `resync()` confirms a display is awake again.
    func displaysWillSleep() {
        if gate.suspend() { Log.logger.info("displays sleeping — reconcile suspended") }
    }

    // MARK: - App tracking

    func addApp(pid: pid_t) {
        guard pid != getpid(), apps[pid] == nil else { return }
        let axApp = AXApplication(pid: pid, sink: self)
        apps[pid] = axApp
        axApp.start()
        var dirty: Set<SpaceID> = []
        reconcileApp(pid: pid, dirty: &dirty)   // tab-aware adopt/rebind/skip
        retile(dirty: dirty)
    }

    func removeApp(pid: pid_t) {
        guard let axApp = apps[pid] else { return }
        axApp.stop()
        apps.removeValue(forKey: pid)
        let tiled = allTrees.flatMap { $0.windowIDs }.filter { registry.window(for: $0)?.pid == pid }
        // Windows in no tree must not leak either.
        let untiled = registry.floating.union(registry.minimized).filter { registry.window(for: $0)?.pid == pid }
        var changed: Set<SpaceID> = []
        for id in tiled {
            if let tree = forget(id) { changed.insert(tree.space) }
        }
        untiled.forEach { forget($0) }
        retile(dirty: changed)                                     // only active trees apply frames
    }

    // MARK: - Window adoption / filtering

    func considerWindow(_ element: AXUIElement, pid: pid_t, retile doRetile: Bool, focus: Bool = false) {
        guard registry.id(for: element) == nil else { return }
        let window = AXWindow(element: element, pid: pid)
        guard isTileable(window) else { return }
        let id = registry.register(window)

        if shouldFloat(window, pid: pid) {
            registry.setFloating(id, true)
            Log.logger.debug("float \(id) \(window.title ?? "?")")
            return
        }
        insertManaged(id: id, window: window, retile: doRetile, focus: focus)
    }

    /// Insert an already-registered, non-floating window into its current Space's tree and
    /// (optionally) retile. Sticky windows (spanning every desktop) are floated instead.
    /// Shared by `considerWindow` (first adoption) and `windowDeminimized` (restore from minimize).
    private func insertManaged(id: WinID, window: AXWindow, retile doRetile: Bool, focus: Bool) {
        let display = displayForWindow(window)
        let (space, sticky) = resolveSpace(window, display: display)
        if sticky {   // spans every desktop — can't live in a single tree.
            registry.setFloating(id, true)
            Log.logger.debug("float (sticky) \(id) \(window.title ?? "?")")
            return
        }
        let tree = ensureTree(space: space, display: display)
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
        registry.setFloating(id, true)
        tree.workspaceFloat?.floated.insert(id)
        return true
    }

    func isTileable(_ window: AXWindow) -> Bool {
        guard window.subrole == (kAXStandardWindowSubrole as String) else { return false }
        if window.isMinimized || window.isFullscreen { return false }
        return window.isResizable
    }

    private func shouldFloat(_ window: AXWindow, pid: pid_t) -> Bool {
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
    private var allTrees: [BSPTree] { Array(trees.values) + parkedTrees }
    private func anyTreeContaining(_ id: WinID) -> BSPTree? { allTrees.first { $0.contains(id) } }

    /// Remove every trace of a managed window: its leaf (in `tree`, or wherever it lives,
    /// parked trees included), registry entry, desired frame, zoom/focus/sticky references,
    /// and any parked tree the removal emptied. Returns the tree it was removed from so
    /// callers can retile. `newFocus` overrides the fallback focus (the tree's remembered one).
    /// Not for minimize — a minimized window must stay registered (`windowMinimized`).
    @discardableResult
    func forget(_ id: WinID, tree: BSPTree? = nil, newFocus: WinID? = nil) -> BSPTree? {
        let tree = tree ?? anyTreeContaining(id)
        if let tree {
            detach(id, from: tree, newFocus: newFocus)
        } else {                                        // not in any tree: still drop the bookkeeping
            desiredFrames.removeValue(forKey: id)
            stickyOnce.remove(id)
            if zoomedID == id { zoomedID = nil }
            if focusedID == id { focusedID = newFocus }
        }
        registry.unregister(id)
        pruneEmptyParkedTrees()
        return tree
    }

    /// Remove `id` from `tree` and drop the per-window tiling bookkeeping tied to its slot —
    /// desired frame, sticky observation, zoom — repointing focus to the tree's remembered
    /// window (or `newFocus`) when `id` was focused. The shared core of every "window leaves a
    /// tree" path (`forget`, `windowMinimized`, reconcile re-home/float); callers layer their
    /// own extra cleanup (registry unregister, minimize park, re-insert elsewhere) on top.
    func detach(_ id: WinID, from tree: BSPTree, newFocus: WinID? = nil) {
        tree.remove(id)
        clearSlotBookkeeping(id, from: tree, newFocus: newFocus)
    }

    /// Drop the per-window tiling bookkeeping tied to `id`'s slot — desired frame, sticky
    /// observation, zoom — repointing focus to `tree`'s remembered window (or `newFocus`)
    /// when `id` was the focused one. Everything `detach` does EXCEPT removing the leaf, so a
    /// batch re-home can prune many windows from a tree in one pass (`removeAll`) and still
    /// shed each one's bookkeeping identically. Call after the removal — it reads the already
    /// repaired `tree.focused`.
    func clearSlotBookkeeping(_ id: WinID, from tree: BSPTree, newFocus: WinID? = nil) {
        desiredFrames.removeValue(forKey: id)
        stickyOnce.remove(id)
        if zoomedID == id { zoomedID = nil }
        if focusedID == id { focusedID = newFocus ?? tree.focused }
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
            if let f = id == zoomedID ? computedFrames(for: tree)?[id] : desiredFrames[id] { out[id] = f }
        }
        return out
    }

    /// `tree`'s layout on its display, before any zoom override. nil if the display is gone.
    private func computedFrames(for tree: BSPTree) -> [WinID: CGRect]? {
        guard let screen = screens.screen(for: tree.display) else { return nil }
        let area = screens.tilingAreaAX(for: screen, outerGap: config.gaps.outer)
        return LayoutEngine.computeFrames(root: tree.root, area: area, innerGap: config.gaps.inner)
    }

    /// A window's on-screen frame: the pass snapshot when one is active (and holds the
    /// window), otherwise a live AX read.
    func currentFrame(_ id: WinID) -> CGRect? {
        passFrames?[id] ?? registry.window(for: id)?.frame
    }

    private func displayForWindow(_ window: AXWindow) -> DisplayID {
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

    /// The frame to seed a newly-inserted leaf's split from: the tree's focused window's
    /// desired frame, if any. nil when the tree is empty or its focus has no recorded frame —
    /// the caller supplies a fallback (the window's own frame) or lets `BSPTree.insert` pick.
    func insertionHint(for tree: BSPTree) -> CGRect? { tree.focused.flatMap { desiredFrames[$0] } }

    // MARK: - Tiling

    func retileAll() { trees.values.forEach { retile($0) } }

    /// Retile just the Spaces a change dirtied. Skips any that have no tree.
    func retile(dirty: Set<SpaceID>) {
        for s in dirty { if let t = trees[s] { retile(t) } }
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
        var frames = LayoutEngine.computeFrames(root: tree.root, area: area, innerGap: config.gaps.inner)
        if let z = zoomedID, tree.contains(z) { frames[z] = area }   // fullscreen override
        for (id, rect) in frames { desiredFrames[id] = rect }
        guard isActive(tree) || force else { return }
        Tiler.apply(frames, registry: registry, current: passFrames)
        // Only while it has focus, so a float the user opened over it isn't buried.
        if let z = zoomedID, z == focusedID, tree.contains(z) { registry.window(for: z)?.raise() }
        // Keep the halo tracking the focused window's new slot on resize/move/reflow.
        if let fid = focusedID, tree.contains(fid) { notifyFocusOverlay(pulse: false) }
        refreshStickyState()   // catch implicit clears (zoom removed, workspace-float toggled) too
    }

    // MARK: - AXEventSink

    func windowCreated(_ element: AXUIElement, pid: pid_t) {
        // Capture before the reconcile: which leaves already existed (a rebind reuses an old
        // id and must not relocate) and where the user is working — a focus event during
        // adoption can already have moved `focusedID` onto the new window.
        let before = Set(trees.values.flatMap(\.windowIDs))
        let anchor = focusedID.flatMap { treeContaining($0) }
        var dirty: Set<SpaceID> = []
        reconcileApp(pid: pid, dirty: &dirty)   // adopt OR rebind OR ignore
        relocateFreshWindow(element, pid: pid, bornBefore: before, anchor: anchor)
        if let id = registry.id(for: element) { setFocused(id) }        // nil ⇒ ignored background tab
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
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
        detach(id, from: src)
        insert(id, into: anchor)
        retile(src)
        retile(anchor)
        Log.logger.debug("relocate new window \(id) to focused workspace (display \(anchor.display) space \(anchor.space))")
    }

    func windowDestroyed(_ element: AXUIElement, pid: pid_t) {
        guard let id = registry.id(for: element) else { return }   // misdirected destroy → poll reap handles it
        // A native tab close where a sibling is promoted to front: keep the tile, show the
        // sibling (rebind) instead of collapsing the layout.
        if !registry.isFloating(id), let tree = treeContaining(id), isActive(tree),
           let promoted = promotedTabSibling(forClosing: id, pid: pid) {
            registry.rebind(id, to: promoted, pid: pid)
            apps[pid]?.observe(window: promoted)
            focusedID = id
            tree.focused = id
            Log.logger.debug("tab close rebind \(id) → promoted sibling")
            retile(tree)
            return
        }
        let tree = forget(id)                          // could be parked (its monitor is asleep)
        if let tree { retile(tree) }                   // no-op for a parked tree (display gone)
        notifyFocusOverlay(pulse: false)               // hide/reposition after focus fell away
    }

    /// A tiled window was minimized: remove it from its tree and reflow the rest so no empty
    /// slot is left (like a close, but the window stays registered and parked in
    /// `registry.minimized` for `windowDeminimized` to restore). Gated by `reflow_on_minimize`.
    func windowMinimized(_ element: AXUIElement, pid: pid_t) {
        guard config.layout.reflowOnMinimize else { return }
        guard let id = registry.id(for: element), !registry.isFloating(id) else { return }
        guard let tree = anyTreeContaining(id) else { return }   // already out of a tree → nothing to do
        detach(id, from: tree)                         // drops the stale desired frame too
        registry.setMinimized(id, true)
        pruneEmptyParkedTrees()
        Log.logger.debug("minimize park \(id)")
        retile(tree)
        notifyFocusOverlay(pulse: false)   // detach's focus shift won't fire retile's notify if the tree isn't active
    }

    /// A window was un-minimized: re-insert it into its current Space's tree and reflow.
    /// A window we never managed (created minimized, or reflow was off when it minimized)
    /// hits the `id == nil` branch and is adopted fresh.
    func windowDeminimized(_ element: AXUIElement, pid: pid_t) {
        guard let id = registry.id(for: element) else {
            considerWindow(element, pid: pid, retile: true, focus: true)
            return
        }
        guard registry.isMinimized(id) else { return }   // not one we parked (e.g. a floating window)
        registry.setMinimized(id, false)
        guard let window = registry.window(for: id) else { return }
        Log.logger.debug("deminimize restore \(id)")
        insertManaged(id: id, window: window, retile: true, focus: true)
    }

    func focusChanged(pid: pid_t) { refreshFocus(pid: pid) }
    func appActivated(pid: pid_t) { refreshFocus(pid: pid) }

    /// Update the focus cache from an app's AX-focused window. Fast path (cache-only, no CG
    /// call) when that window is already managed. When it isn't — a switch to a background tab
    /// — reconcile the app first so the tab group's leaf rebinds to the now-front element, then
    /// read the id back. Never steals OS focus.
    private func refreshFocus(pid: pid_t) {
        guard let focused = apps[pid]?.focusedWindow() else { return }
        if let id = registry.id(for: focused) { setFocused(id); return }
        guard manageTabs else { return }
        // A switch to a background tab: reconcile so the group's leaf rebinds to the now-front
        // tab, then adopt the resulting focus. AX event order isn't guaranteed — a brand-new
        // window can be adopted here before its `windowCreated` fires — so this path needs the
        // relocation anchor too, captured before the reconcile for the same reasons.
        let before = Set(trees.values.flatMap(\.windowIDs))
        let anchor = focusedID.flatMap { treeContaining($0) }
        var dirty: Set<SpaceID> = []
        reconcileApp(pid: pid, dirty: &dirty)
        relocateFreshWindow(focused, pid: pid, bornBefore: before, anchor: anchor)
        if let id = registry.id(for: focused) { setFocused(id) }    // now == the rebound leaf
        retile(dirty: dirty)
    }

    func windowMovedOrResized(_ element: AXUIElement, pid: pid_t) {
        guard let id = registry.id(for: element) else { return }
        // A floating window carries its focus border along as it's dragged/resized — it has no
        // tiled slot to snap back to, so just reposition the overlay when it's the focused one.
        if registry.isFloating(id) {
            if id == focusedID { notifyFocusOverlay(pulse: false) }
            return
        }
        guard zoomedID != id else { return }
        guard let tree = treeContaining(id),
              let desired = desiredFrames[id],
              let window = registry.window(for: id),
              let current = window.frame else { return }
        // If a tiled window drifted from its computed slot, the user dragged it: snap back.
        // Unless it is on its way into native fullscreen, where a write fights the animation.
        if !rectsApproxEqual(current, desired, Self.snapBackTolerance), !window.isFullscreen { retile(tree) }
    }

    // MARK: - Focus

    /// Keep `focusedID` pointing at a window on a visible desktop. When the cache is already
    /// valid this is a no-op; otherwise it adopts the deterministic `preferredActiveFocus()`.
    /// Cache-only unless `moveFocus` (a genuine user Space switch) — so the backstop poll,
    /// app activation and display reconfig repair the cache without yanking OS focus. This
    /// also rescues a `focusedID` left pointing at a *parked* window (the old reassert no-op'd
    /// there because `treeContaining` skips parked trees).
    func repairFocusCache(moveFocus: Bool) {
        if let fid = focusedID, let tree = treeContaining(fid), isActive(tree) { return }
        if focusedFloat() != nil { return }   // a float is in no tree, but its focus is just as valid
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
        // Focusing another tile on a zoomed desktop ends the zoom. Otherwise the next retile
        // raises the zoomed window again and the keyboard goes to a window nobody can see.
        if let zoomed = zoomedID, zoomed != id, let tree, tree.contains(zoomed) {
            zoomedID = nil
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
            guard let window = registry.window(for: id), !registry.isMinimized(id),
                  !window.isFullscreen, floatIsOnActiveSpace(window),
                  let frame = window.frame else { return nil }
            ax = frame
        } else {
            guard let tree = treeContaining(id), isActive(tree) else { return nil }
            if id == zoomedID || registry.window(for: id)?.isFullscreen == true { return nil }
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

    /// Flash a mode change on the bezel. Gated by `hud.enabled`. Resolves the display via
    /// `displayForID(focusedID)` — not `focusedDisplay()`, which goes through the tree and
    /// fails for a just-floated window (no longer in any tree) — and ships its visible frame
    /// in Cocoa coords, ready for the panel with no AX flip.
    func emitHud(_ event: HudEvent) {
        guard config.hud.enabled else { return }
        let display = focusedID.flatMap { displayForID($0) } ?? screens.displayIDs.first ?? 0
        guard let screen = screens.screen(for: display) else { return }
        onHudEvent?(event, screen.visibleFrame)
    }

    /// The sticky modes in effect on the desktops you can see (a window zoomed, the focused
    /// window floating, or the desktop in workspace-float mode). Internal so the status item
    /// can seed from it before the first push.
    func currentStickyState() -> StickyState {
        StickyState(zoomed: zoomedID.flatMap { treeContaining($0) }.map(isActive) ?? false,
                    focusedFloating: focusedFloat() != nil,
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

    /// The frontmost app's focused window, if it is a visible tile.
    private func liveFocusedTile() -> (WinID, BSPTree)? {
        guard let element = liveFocusedWindow()?.element, let id = registry.id(for: element),
              let tree = treeContaining(id), isActive(tree) else { return nil }
        return (id, tree)
    }

    /// The window a focus recovery should land on, chosen deterministically: the frontmost
    /// app's AX-focused window if it's tiled on an active tree (what the user is really
    /// looking at), else the remembered window on the display the user was working on. Never
    /// one on another monitor: switching to an empty desktop must not send focus elsewhere.
    /// Before anything has had focus, the lowest `(display, space)` wins, since `trees` is a
    /// Dictionary and `first(where:)` would pick an arbitrary one.
    func preferredActiveFocus() -> (WinID, BSPTree)? {
        if let live = liveFocusedTile() { return live }
        let home = lastFocusedDisplay.flatMap { activeSpace[$0] == nil ? nil : $0 }
        let candidates = trees.values
            .filter { isActive($0) && $0.focused != nil && (home == nil || $0.display == home) }
            .sorted { ($0.display, $0.space) < ($1.display, $1.space) }
        if let tree = candidates.first, let id = tree.focused { return (id, tree) }
        return nil
    }

    /// The (window, tree) a tile command should act on: the focused window, and only if it is
    /// a tile on a visible desktop. `focusedID` is a cache fed by AX focus events, which fire
    /// unreliably across desktop switches, so when it names anything else ask macOS once.
    ///
    /// Never falls back to some other tile. With a float, a fullscreen window or an empty
    /// desktop in front, guessing would zoom, resize or send away a window the user isn't
    /// looking at. nil means the command does nothing.
    func activeTarget() -> (WinID, BSPTree)? {
        refreshActiveSpaces()                                    // a switch may not have been announced yet
        if let fid = focusedID, let tree = treeContaining(fid), isActive(tree) {
            return (fid, tree)                                   // cache valid & visible
        }
        guard focusedFloat() == nil, let (id, tree) = liveFocusedTile() else { return nil }
        setFocused(id)                                           // self-heal the cache
        return (id, tree)
    }

    /// The focused window when it is a float the user can see, else nil.
    func focusedFloat() -> WinID? {
        guard let fid = focusedID, isVisibleFloat(fid) else { return nil }
        return fid
    }

    func isVisibleFloat(_ id: WinID) -> Bool {
        guard registry.isFloating(id), !registry.isMinimized(id),
              let window = registry.window(for: id) else { return false }
        // Hidden only if macOS says so. When its desktop can't be read, assume the user sees it:
        // the other guess would hand its commands to a different window.
        guard spaces.isAvailable, let wid = spaces.cgWindowID(for: window.element),
              case let ids = spaces.spaceIDs(for: wid), ids.count == 1 else { return true }
        return activeSpace.contains { $0.value == ids[0] && !fullscreenDisplays.contains($0.key) }
    }

    /// The window macOS itself says has focus right now, whether or not briarWM manages it.
    /// `focusedID` skips dialogs and fixed-size windows, so it can name the window behind the
    /// one the user is looking at. Anything that can lose work has to ask here instead.
    func liveFocusedWindow() -> AXWindow? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        let app = apps[pid]?.element ?? AXUIElementCreateApplication(pid)
        return AXClient.element(app, kAXFocusedWindowAttribute as String)
            .map { AXWindow(element: $0, pid: pid) }
    }

    /// Assert OS keyboard focus onto a managed window (and update the cache).
    func focus(windowID id: WinID) {
        guard let window = registry.window(for: id) else { return }
        setFocused(id)
        // Bring the target's process frontmost and make its window key. On macOS 14+ this
        // SkyLight path is the only reliable cross-app focus transfer; activate() is only a
        // fallback for when the private symbols are unavailable (and is itself unreliable).
        if !spaces.raiseAndFocus(window.element, pid: window.pid) {
            NSRunningApplication(processIdentifier: window.pid)?.activate()
        }
        window.focus()   // AX: mark the window main/focused and raise within its app
    }
}

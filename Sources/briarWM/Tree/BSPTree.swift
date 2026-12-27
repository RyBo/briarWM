import CoreGraphics

enum InsertAt: String {
    case after, before
}

/// How the auto-split orientation is picked for a new insert (config `auto_split`),
/// when no bspwm-style preselection is set.
enum AutoSplit {
    /// Split along the focused window's longer edge (bspwm default).
    case longerEdge
    /// Always split horizontally (side-by-side).
    case horizontal
    /// Always split vertically (stacked).
    case vertical

    init?(token: String) {
        switch token.lowercased() {
        case "longer_edge": self = .longerEdge
        case "horizontal": self = .horizontal
        case "vertical": self = .vertical
        default: return nil
        }
    }
}

/// Snapshot captured when a desktop enters workspace-float mode, so toggle-off can
/// rebuild the exact prior tiled layout. All members are pure (`BSPNode`/`WinID`/
/// `LayoutPreset`), so the state travels with the tree through parking and display
/// re-pointing for free.
struct WorkspaceFloatState {
    /// The tiled shape at toggle-on. Holds live nodes — WinIDs are session-stable, so no
    /// serialization is needed to reattach on toggle-off.
    var savedRoot: BSPNode?
    var savedFocused: WinID?
    var savedPreset: LayoutPreset?
    /// Windows this mode floated, plus any adopted while it was on. Toggle-off tiles the
    /// survivors of this set back into `savedRoot`.
    var floated: Set<WinID>
}

/// One BSP tree per display. Pure data structure + algorithms; knows nothing
/// about the Accessibility API. Geometry-dependent operations (focus/resize)
/// take a precomputed `frames` map so they stay testable.
final class BSPTree {
    /// The display this tree tiles. Mutable because a parked tree — one whose monitor slept
    /// or was unplugged — is re-pointed onto the display it returns on, whose
    /// CGDirectDisplayID may have been reassigned across the reconnection.
    var display: DisplayID
    /// The macOS Space (desktop) this tree tiles. Each Space belongs to exactly one
    /// display, so `(space)` uniquely identifies a tree. Defaults to `0` so existing
    /// callers/tests that only care about the display compile unchanged.
    let space: SpaceID
    var root: BSPNode?
    var focused: WinID?
    /// bspwm-style preselection: orientation to use for the *next* insert.
    var preselect: Orientation?
    /// The canonical preset this tree was last snapped to (via `cycle layout`), or
    /// nil if it's an organic BSP tree. Remembered per-Space so cycling advances from
    /// where it left off; goes stale once a window is inserted/removed, which is fine —
    /// the next cycle press just rebuilds from the first preset onward.
    var layoutPreset: LayoutPreset?
    /// Non-nil while this desktop is in workspace-float mode: the tree is emptied (so every
    /// hot path treats it as inert) and this holds the shape to snap back to on toggle-off.
    var workspaceFloat: WorkspaceFloatState?

    init(display: DisplayID, space: SpaceID = 0) {
        self.display = display
        self.space = space
    }

    var isEmpty: Bool { root == nil }
    var windowIDs: [WinID] { root?.leafWindowIDs() ?? [] }
    func contains(_ id: WinID) -> Bool { root?.findLeaf(id) != nil }

    // MARK: - Insert

    /// Insert `win` by splitting the focused leaf (bspwm "automatic" mode).
    /// `focusedFrame` is the current rect of the focused window, used to pick the
    /// split orientation along its longer edge when no preselection is set.
    /// `ratio` is the new split's share for its first child (config `default_ratio`).
    func insert(_ win: WinID,
                focusedFrame: CGRect? = nil,
                insertAt: InsertAt = .after,
                autoSplit: AutoSplit = .longerEdge,
                ratio: Double = 0.5) {
        // A single leaf is just the degenerate subtree; `insertSubtree` sets `focused`
        // to the subtree's leftmost leaf, which for one leaf is `win` — same as before.
        insertSubtree(BSPNode(leaf: win), focusedFrame: focusedFrame,
                      insertAt: insertAt, autoSplit: autoSplit, ratio: ratio)
    }

    /// Insert a prebuilt subtree by splitting the focused leaf — `insert` generalized
    /// from a leaf to a node. Empty tree ⇒ the subtree becomes the root verbatim.
    /// Consumes `preselect` like insert does. `focused` moves to the subtree's leftmost leaf.
    func insertSubtree(_ node: BSPNode,
                       focusedFrame: CGRect? = nil,
                       insertAt: InsertAt = .after,
                       autoSplit: AutoSplit = .longerEdge,
                       ratio: Double = 0.5) {
        guard let root = root else {
            node.parent = nil
            self.root = node
            focused = node.leftmostLeaf().windowID
            return
        }

        // `findLeaf`/`rightmostLeaf` return leaves, so `windowID` below is always non-nil.
        let target = focused.flatMap { root.findLeaf($0) } ?? root.rightmostLeaf()
        guard let oldWin = target.windowID else { return }

        let orientation = preselect ?? autoOrientation(focusedFrame, autoSplit: autoSplit)
        preselect = nil

        let oldLeaf = BSPNode(leaf: oldWin)
        let (first, second) = (insertAt == .after) ? (oldLeaf, node) : (node, oldLeaf)
        // Same limits as `resize`: a config typo like `default_ratio: 5` must not make a window
        // wider than the screen or zero points wide.
        let split = BSPNode(split: orientation, ratio: Self.clampRatio(ratio), first: first, second: second)
        replace(target, with: split)
        focused = node.leftmostLeaf().windowID
    }

    private static let minRatio = 0.05
    static func clampRatio(_ r: Double) -> Double { r.isFinite ? max(minRatio, min(1 - minRatio, r)) : 0.5 }

    private func autoOrientation(_ frame: CGRect?, autoSplit: AutoSplit) -> Orientation {
        switch autoSplit {
        case .horizontal: return .horizontal
        case .vertical: return .vertical
        case .longerEdge:
            guard let f = frame else { return .horizontal }
            return f.width >= f.height ? .horizontal : .vertical
        }
    }

    // MARK: - Remove

    /// Remove `win`, collapsing its parent split and promoting the sibling.
    func remove(_ win: WinID) {
        guard let node = root?.findLeaf(win) else { return }
        guard let parent = node.parent else {
            // `node` is the root.
            root = nil
            focused = nil
            return
        }
        guard case .split(_, _, let a, let b) = parent.kind else { return }
        let sibling = (a === node) ? b : a
        replace(parent, with: sibling)

        // Refocus if the focused window is no longer present.
        if focused == nil || root?.findLeaf(focused!) == nil {
            focused = sibling.leftmostLeaf().windowID
        }
    }

    /// Remove all of `ids` in one pass, preserving the survivors' relative structure.
    /// Repairs `focused` if it was removed.
    func removeAll(_ ids: Set<WinID>) {
        guard !ids.isEmpty else { return }
        root = root?.pruned(keeping: { !ids.contains($0) })
        if focused == nil || root?.findLeaf(focused!) == nil {
            focused = root?.leftmostLeaf().windowID   // nil when the tree is now empty
        }
    }

    /// Swap `replace`d node into the slot held by `node` in its parent (or root).
    private func replace(_ node: BSPNode, with newNode: BSPNode) {
        guard let p = node.parent else {
            root = newNode
            newNode.parent = nil
            return
        }
        guard case .split(let o, let r, let a, let b) = p.kind else { return }
        if a === node {
            p.kind = .split(orientation: o, ratio: r, first: newNode, second: b)
        } else {
            p.kind = .split(orientation: o, ratio: r, first: a, second: newNode)
        }
        newNode.parent = p
    }

    // MARK: - Focus (geometry-based)

    /// The window a person would point at when asked "what's to the `direction` of this one".
    /// Needs only `frames`, which may span several trees.
    ///
    /// A neighbour has to lie past the edge facing `direction`. Among those, one level with
    /// the source beats one off to the side, then the nearest edge wins, then the longest
    /// shared border, then the topmost and leftmost. Comparing edges rather than centers is
    /// what lets a short window reach the tall one beside it, and the last rules make a tie
    /// give the same answer every time instead of following dictionary order.
    static func adjacent(to win: WinID, direction: Direction, frames: [WinID: CGRect]) -> WinID? {
        guard let src = frames[win] else { return nil }
        let slack: CGFloat = 2          // frames are rounded to whole points
        let horizontal = direction.orientation == .horizontal

        /// Lower is better, compared left to right.
        func score(_ r: CGRect) -> [CGFloat]? {
            let distance: CGFloat
            switch direction {
            case .left:  distance = src.minX - r.maxX
            case .right: distance = r.minX - src.maxX
            case .up:    distance = src.minY - r.maxY     // AX top-left: up = smaller y
            case .down:  distance = r.minY - src.maxY
            }
            guard distance >= -slack else { return nil }
            let shared = horizontal ? min(src.maxY, r.maxY) - max(src.minY, r.minY)
                                    : min(src.maxX, r.maxX) - max(src.minX, r.minX)
            let level = shared > slack
            // `shared` is negative for a window off to the side, so it also ranks those by
            // how far off they are.
            return [level ? 0 : 1, max(0, distance), -shared, r.minY, r.minX]
        }

        let ranked = frames.compactMap { id, rect -> (id: WinID, score: [CGFloat])? in
            guard id != win, let s = score(rect) else { return nil }
            return (id, s)
        }
        return ranked.min { a, b in
            a.score == b.score ? a.id.rawValue < b.id.rawValue : a.score.lexicographicallyPrecedes(b.score)
        }?.id
    }

    // MARK: - Move / swap

    /// Swap the windows held by two leaves (preserves tree shape).
    func swap(_ a: WinID, _ b: WinID) {
        guard a != b, let na = root?.findLeaf(a), let nb = root?.findLeaf(b) else { return }
        na.kind = .leaf(b)
        nb.kind = .leaf(a)
    }

    // MARK: - Resize

    /// Resize the focused window relative to itself: `direction` slides the relevant
    /// divider toward that side, expanding the window that way (`right`/`down` move the
    /// divider toward +ratio, `left`/`up` toward −ratio). When the window is flush against
    /// the screen on that side there is nothing to expand into, so the opposite divider is
    /// pulled in instead and the window shrinks — it still responds. Either way the chosen
    /// divider moves in `direction`, so opposite directions reverse each other.
    func resize(_ win: WinID,
                direction: Direction,
                deltaPx: CGFloat,
                frames: [WinID: CGRect],
                minRatio: Double = 0.05) {
        guard let leaf = root?.findLeaf(win) else { return }
        let wantOrientation = direction.orientation
        let forward = (direction == .right || direction == .down)  // divider slides toward +ratio

        // Prefer the ancestor split whose divider — sliding toward `direction` — EXPANDS the
        // focused window (its subtree is on the side that grows). Fall back to the nearest
        // split where that same motion shrinks it: used when the window is flush to the screen
        // on `direction`'s side and so cannot expand that way.
        var expand: BSPNode?
        var shrink: BSPNode?
        var child: BSPNode = leaf
        var cursor = leaf.parent
        while let n = cursor {
            if case .split(let o, _, let a, _) = n.kind, o == wantOrientation {
                let isFirst = (a === child)
                // Sliding the divider toward `direction` grows the first child iff `forward`.
                if isFirst == forward { if expand == nil { expand = n } }
                else if shrink == nil { shrink = n }
            }
            child = n
            cursor = n.parent
        }

        guard let target = expand ?? shrink,
              case .split(let o, let r, let a, let b) = target.kind else {
            return  // No split on this axis: the window spans the full extent. No-op.
        }
        let rect = boundingRect(of: target, frames: frames)
        let extent = (o == .horizontal) ? rect.width : rect.height
        guard extent > 0 else { return }
        let dr = Double(deltaPx) / Double(extent)
        let clamped = Swift.max(minRatio, Swift.min(1 - minRatio, r + (forward ? dr : -dr)))
        target.kind = .split(orientation: o, ratio: clamped, first: a, second: b)
    }

    private func boundingRect(of node: BSPNode, frames: [WinID: CGRect]) -> CGRect {
        let rects = node.leafWindowIDs().compactMap { frames[$0] }
        guard let first = rects.first else { return .zero }
        return rects.dropFirst().reduce(first) { $0.union($1) }
    }

    // MARK: - Balance / toggle

    /// Give every window the same area. Each split is shared by window count, since an even
    /// 50/50 at every level is what opening windows already produces: one large, the rest
    /// halving each time.
    func balance() {
        if let r = root { balanceNode(r) }
    }

    /// Returns the number of windows under `n`.
    @discardableResult
    private func balanceNode(_ n: BSPNode) -> Int {
        guard case .split(let o, _, let a, let b) = n.kind else { return 1 }
        let left = balanceNode(a), right = balanceNode(b)
        n.kind = .split(orientation: o, ratio: Double(left) / Double(left + right), first: a, second: b)
        return left + right
    }

    /// Flip the orientation of the focused window's parent split, returning the new
    /// orientation — or nil when there's no split to flip (a lone leaf), so the caller can
    /// stay silent for a no-op.
    @discardableResult
    func toggleSplitOrientation(of win: WinID) -> Orientation? {
        guard let leaf = root?.findLeaf(win),
              let p = leaf.parent,
              case .split(let o, let r, let a, let b) = p.kind else { return nil }
        let flipped = o.flipped
        p.kind = .split(orientation: flipped, ratio: r, first: a, second: b)
        return flipped
    }

    // MARK: - Presets

    /// Rebuild the whole tree into `preset`, keeping the same window set and order.
    /// Manual ratios/split toggles are discarded by design (a preset is canonical).
    func applyPreset(_ preset: LayoutPreset, mainRatio: Double = 0.6) {
        let ids = root?.leafWindowIDs() ?? []
        guard !ids.isEmpty else { return }
        root = preset.build(ids, mainRatio: Self.clampRatio(mainRatio))
        layoutPreset = preset
        // The window set is unchanged, so `focused` stays valid; re-point defensively.
        if let f = focused, root?.findLeaf(f) == nil {
            focused = root?.leftmostLeaf().windowID
        }
    }

    // MARK: - Workspace float

    /// Enter workspace-float mode: capture the tiled shape and empty the tree so every hot
    /// path (retile, rehome, reap, focus overlay) skips this desktop's windows as floats.
    /// Returns the ids the caller must float. No-op returning `[]` if already in the mode.
    func enterWorkspaceFloat() -> [WinID] {
        guard workspaceFloat == nil else { return [] }
        let ids = windowIDs
        workspaceFloat = WorkspaceFloatState(savedRoot: root, savedFocused: focused,
                                             savedPreset: layoutPreset, floated: Set(ids))
        root = nil
        focused = nil
        layoutPreset = nil
        return ids
    }

    /// Exit workspace-float mode: rebuild the saved shape over the windows in `returning`
    /// (the survivors — ids closed or dragged away are dropped) and re-insert any newcomers.
    /// No-op if not in the mode.
    func exitWorkspaceFloat(returning: [WinID],
                            insertAt: InsertAt = .after,
                            autoSplit: AutoSplit = .longerEdge,
                            ratio: Double = 0.5) {
        guard let state = workspaceFloat else { return }
        workspaceFloat = nil
        // Windows manually unfloated during the mode already live in the tree; capture them
        // before the root swap so it doesn't orphan them.
        let preexisting = windowIDs
        let returningSet = Set(returning)
        root = state.savedRoot?.pruned(keeping: { returningSet.contains($0) })
        layoutPreset = state.savedPreset
        // Insert anything the saved shape didn't place: manually-tiled leftovers plus any
        // returning id adopted while floating (no slot in the old shape).
        let placed = Set(root?.leafWindowIDs() ?? [])
        for id in preexisting + returning.filter({ !placed.contains($0) }) where root?.findLeaf(id) == nil {
            insert(id, insertAt: insertAt, autoSplit: autoSplit, ratio: ratio)
        }
        // Restore focus last — each `insert` above moves `focused` onto the inserted leaf.
        if let saved = state.savedFocused, root?.findLeaf(saved) != nil {
            focused = saved
        } else {
            focused = root?.leftmostLeaf().windowID
        }
    }
}

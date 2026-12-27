import Foundation
import Testing
@testable import briarWM

/// Random operation sequences checked against a plain ordered list of window ids. The list is
/// the oracle: it says which windows must exist and in what in-order position after every step.
@Suite struct TreePropertyTests {

    private struct Machine {
        var rng: SeededRNG
        let tree = BSPTree(display: 1)
        var all: [WinID] = []            // expected in-order leaves, away windows included
        var gone: Set<WinID> = []        // the away ones
        var order: [WinID] { all.filter { !gone.contains($0) } }
        var saved: [WinID]?              // expected leaves captured on entering workspace float
        var savedGone: Set<WinID> = []
        var savedFocus: WinID?
        var nextID: UInt = 1
        let area: CGRect
        let gap: CGFloat
        var log: [String] = []
        var layoutsChecked = 0

        init(seed: UInt64) {
            rng = SeededRNG(seed: seed)
            area = Fuzz.areas.randomElement(using: &rng)!
            gap = [0, 5, 10, 20].randomElement(using: &rng)!
        }

        var frames: [WinID: CGRect] { LayoutEngine.computeFrames(root: tree.visibleRoot, area: area, innerGap: gap) }
        mutating func fresh() -> WinID { defer { nextID += 1 }; return WinID(nextID) }
        mutating func subset(_ ids: [WinID], _ p: Double) -> [WinID] { ids.filter { _ in rng.chance(p) } }

        mutating func place(_ ids: [WinID], _ at: InsertAt) {
            // With every window away the new ones go beside all of them.
            let i = tree.focused.flatMap { all.firstIndex(of: $0) }
            all.insert(contentsOf: ids, at: at == .after ? i.map { $0 + 1 } ?? all.count : i ?? 0)
        }

        mutating func step() -> String? {
            let at: InsertAt = Bool.random(using: &rng) ? .after : .before
            let split: AutoSplit = [.longerEdge, .horizontal, .vertical].randomElement(using: &rng)!
            let ratio = Double.random(in: 0.1...0.9, using: &rng)
            let f = frames
            let any = order.randomElement(using: &rng)
            var expectedFocus = tree.focused
            var focusMayMove = false

            switch Int.random(in: 0..<19, using: &rng) {
            case 0...3 where order.count < 14:
                let id = fresh()
                log.append("insert \(id) \(at) \(split) \(ratio)")
                let hadRoot = tree.root != nil
                place([id], at)
                tree.insert(id, focusedFrame: tree.focused.flatMap { f[$0] }, insertAt: at, autoSplit: split, ratio: ratio)
                if hadRoot, tree.preselect != nil { return "preselect survived an insert" }
                expectedFocus = id
            case 4 where order.count < 10:
                let ids = (0..<Int.random(in: 1...4, using: &rng)).map { _ in fresh() }
                let preset = LayoutPreset.allCases.randomElement(using: &rng)!
                log.append("insertSubtree \(preset) \(ids) \(at)")
                place(ids, at)
                tree.insertSubtree(preset.build(ids)!, focusedFrame: nil, insertAt: at, autoSplit: split, ratio: ratio)
                expectedFocus = ids[0]
            case 5, 6:
                guard let id = any else { return nil }
                log.append("remove \(id)")
                focusMayMove = tree.focused == id
                all.removeAll { $0 == id }
                tree.remove(id)
            case 7:
                let closed = Set(subset(all, 0.4))
                log.append("removeAll \(closed)")
                focusMayMove = tree.focused.map(closed.contains) ?? false
                all.removeAll { closed.contains($0) }
                gone.subtract(closed)
                tree.removeAll(closed)
            case 8:
                guard let a = any, let b = order.randomElement(using: &rng) else { return nil }
                log.append("swap \(a) \(b)")
                all.swapAt(all.firstIndex(of: a)!, all.firstIndex(of: b)!)
                tree.swap(a, b)
            case 9, 10:
                guard let id = any else { return nil }
                let dir = [Direction.left, .right, .up, .down].randomElement(using: &rng)!
                let px = CGFloat([5, 40, 200, 5000].randomElement(using: &rng)!)
                log.append("resize \(id) \(dir) \(px)")
                tree.resize(id, direction: dir, deltaPx: px, frames: f)
            case 11:
                guard let id = any else { return nil }
                log.append("toggleSplit \(id)")
                let before = orientations(tree.root)
                // The split seen around the window: the nearest with a window on both sides.
                var parent = tree.root?.findLeaf(id)?.parent
                while let p = parent, case .split(_, _, let a, let b) = p.kind,
                      [a, b].contains(where: { gone.isSuperset(of: $0.leafWindowIDs()) }) { parent = p.parent }
                let was = parent.flatMap { orientations($0).first }
                tree.toggleSplitOrientation(of: id)
                let flips = zip(before, orientations(tree.root)).filter { $0 != $1 }.count
                if let parent, flips != 1 || orientations(parent).first == was {
                    return "toggleSplit must flip the visible parent split and nothing else (\(flips) flipped)"
                }
                if parent == nil, flips != 0 { return "toggleSplit flipped a split nobody can see" }
            case 12:
                log.append("balance")
                tree.balance()
                if !sharedByWindowCount(tree.visibleRoot) { return "balance left an uneven split" }
            case 13:
                let preset = LayoutPreset.allCases.randomElement(using: &rng)!
                log.append("applyPreset \(preset)")
                if !order.isEmpty { all = order; gone = [] }     // a preset has no place for away windows
                tree.applyPreset(preset, mainRatio: ratio)
            case 14:
                if tree.workspaceFloat == nil {
                    log.append("enterWorkspaceFloat")
                    saved = all; savedGone = gone; savedFocus = tree.focused
                    if tree.enterWorkspaceFloat() != order { return "enter returned the wrong windows" }
                    all = []; gone = []
                    expectedFocus = nil
                } else {
                    // Some close, some are minimized meanwhile, some minimized ones come back.
                    let alive = subset(saved!, 0.8)
                    let nowGone = Set(subset(alive, 0.2)).union(alive.filter { savedGone.contains($0) && rng.chance(0.5) })
                    var returning = alive.filter { !nowGone.contains($0) }
                    for _ in 0..<Int.random(in: 0...2, using: &rng) { returning.append(fresh()) }
                    returning.shuffle(using: &rng)
                    log.append("exitWorkspaceFloat \(returning) away \(nowGone) \(at)")
                    let preexisting = order
                    // Opened during the mode and out of sight now: still part of the desktop.
                    let strays = gone.sorted { $0.rawValue < $1.rawValue }
                    all = alive; gone = nowGone.union(strays)
                    var cursor = order.last      // the first newcomer goes beside the last window
                    for id in preexisting + returning.filter({ !saved!.contains($0) }) + strays {
                        let i = cursor.flatMap { all.firstIndex(of: $0) }
                        all.insert(id, at: at == .after ? i.map { $0 + 1 } ?? all.count : i ?? 0)
                        cursor = id
                    }
                    tree.exitWorkspaceFloat(returning: returning, away: nowGone, insertAt: at, autoSplit: split, ratio: ratio)
                    expectedFocus = savedFocus.flatMap { order.contains($0) ? $0 : nil } ?? order.first
                    saved = nil
                }
            case 15, 16:
                guard let id = any else { return nil }
                log.append("sendAway \(id)")
                focusMayMove = tree.focused == id
                gone.insert(id)
                tree.sendAway(id)
            case 17:
                guard let id = gone.randomElement(using: &rng) else { return nil }
                log.append("bringBack \(id)")
                gone.remove(id)
                expectedFocus = tree.focused ?? id
                if Bool.random(using: &rng) { tree.insert(id); expectedFocus = id } else { tree.bringBack(id) }
            default:
                tree.preselect = [nil, .horizontal, .vertical].randomElement(using: &rng)!
                if let id = any { tree.focused = id; expectedFocus = id }
                log.append("focus \(String(describing: any)) preselect \(String(describing: tree.preselect))")
            }

            if let p = structuralProblems(tree).first { return p }
            if tree.allWindowIDs != all { return "all leaves \(tree.allWindowIDs), expected \(all)" }
            if tree.windowIDs != order { return "leaves \(tree.windowIDs), expected \(order)" }
            if !focusMayMove, tree.focused != expectedFocus {
                return "focused \(String(describing: tree.focused)), expected \(String(describing: expectedFocus))"
            }
            return checkSnapshot() ?? checkLayout()
        }

        /// Encode, go through JSON, and rebuild, with some windows failing to resolve. Must match
        /// `pruned` on the live tree exactly.
        mutating func checkSnapshot() -> String? {
            guard let root = tree.root else { return nil }
            let lost = Set(subset(all, 0.2))
            let snap = TreeSnapshotCodec.encode(root) { lost.contains($0) ? nil : WindowServerID($0.rawValue) }
            let want = root.pruned { !lost.contains($0) }
            guard let snap else { return want == nil ? nil : "encode dropped the tree" }
            guard let data = try? JSONEncoder().encode(snap),
                  let back = try? JSONDecoder().decode(NodeSnapshot.self, from: data) else { return "JSON failed" }
            let rebuilt = TreeSnapshotCodec.rebuild(back) { WinID(UInt($0)) }
            return sameShape(rebuilt, want) ? nil : "snapshot round trip changed the tree"
        }

        /// Only holds while every split still has more room than one gap plus a pixel per child.
        mutating func checkLayout() -> String? {
            let f = frames
            if Set(f.keys) != Set(order) { return "frames for \(f.keys), expected \(order)" }
            if f.values.contains(where: { $0.size.width < 0 || $0.size.height < 0 }) { return "negative size" }
            guard tightestSplit(tree.visibleRoot, area, gap) >= gap + 60 else { return nil }
            layoutsChecked += 1
            return layoutProblems(f, area: area, gap: gap).first
        }
    }

    @Test(arguments: Fuzz.shards)
    func operationSequencesKeepTheTreeSound(shard: Int) {
        var layoutsChecked = 0
        for seed in Fuzz.seeds(shard) {
            var m = Machine(seed: seed)
            for _ in 0..<60 {
                if let problem = m.step() {
                    Issue.record("seed \(seed): \(problem)\n\(m.log.joined(separator: "\n"))")
                    return
                }
            }
            layoutsChecked += m.layoutsChecked
        }
        #expect(layoutsChecked > Fuzz.seedsPerShard * 20)   // guard against a vacuous pass
    }

    /// Minimizing, hiding and native fullscreen must not disturb the layout, whatever order the
    /// windows go and return in.
    @Test(arguments: Fuzz.shards)
    func awayWindowsReturnToExactlyTheSameLayout(shard: Int) {
        for seed in Fuzz.seeds(shard) {
            var m = Machine(seed: seed)
            for _ in 0..<20 where m.step() != nil { Issue.record("seed \(seed): setup failed"); return }
            let t = m.tree
            t.away.forEach { t.bringBack($0) }
            let before = t.root?.pruned { _ in true }
            let leaving = t.windowIDs.filter { _ in m.rng.chance(0.6) }.shuffled(using: &m.rng)
            leaving.forEach { t.sendAway($0) }
            #expect(Set(t.windowIDs).isDisjoint(with: leaving))
            leaving.shuffled(using: &m.rng).forEach { t.insert($0) }
            #expect(sameShape(t.root, before) && t.away.isEmpty, "seed \(seed)")
        }
    }

    /// Windows opened one after another, as a user would: nothing may overlap, escape, or vanish.
    @Test(arguments: Fuzz.shards)
    func openingWindowsGivesUsableFrames(shard: Int) {
        for seed in Fuzz.seeds(shard) {
            var rng = SeededRNG(seed: seed)
            let area = Fuzz.areas.randomElement(using: &rng)!
            let gap = CGFloat([0, 5, 10, 20].randomElement(using: &rng)!)
            let t = BSPTree(display: 1)
            for i in 1...8 {
                let f = LayoutEngine.computeFrames(root: t.root, area: area, innerGap: gap)
                t.insert(WinID(UInt(i)), focusedFrame: t.focused.flatMap { f[$0] })
                if rng.chance(0.4) { t.focused = t.windowIDs.randomElement(using: &rng) }
                let now = LayoutEngine.computeFrames(root: t.root, area: area, innerGap: gap)
                #expect(layoutProblems(now, area: area, gap: gap) == [], "seed \(seed), \(i) windows")
            }
        }
    }

    /// README contract: a resize expands toward the arrow, or shrinks if the window is flush to
    /// that screen edge. A window spanning the whole axis has nothing to move.
    @Test(arguments: Fuzz.shards)
    func resizeExpandsTowardTheArrowOrShrinksAtTheEdge(shard: Int) {
        for seed in Fuzz.seeds(shard) {
            var rng = SeededRNG(seed: seed)
            let area = Fuzz.areas.randomElement(using: &rng)!
            let ids = (1...Int.random(in: 2...6, using: &rng)).map { WinID(UInt($0)) }
            for id in ids {
                for dir in [Direction.left, .right, .up, .down] {
                    var shape = rng   // the same tree for every direction
                    let t = BSPTree(display: 1)
                    for new in ids {
                        let f = LayoutEngine.computeFrames(root: t.root, area: area, innerGap: 10)
                        t.insert(new, focusedFrame: t.focused.flatMap { f[$0] })
                        t.focused = t.windowIDs.randomElement(using: &shape)
                    }
                    let f0 = LayoutEngine.computeFrames(root: t.root, area: area, innerGap: 10)
                    t.resize(id, direction: dir, deltaPx: 40, frames: f0)
                    let a = f0[id]!, b = LayoutEngine.computeFrames(root: t.root, area: area, innerGap: 10)[id]!
                    let horizontal = dir.orientation == .horizontal
                    let change = horizontal ? b.width - a.width : b.height - a.height
                    let atLow = horizontal ? abs(a.minX - area.minX) < 0.5 : abs(a.minY - area.minY) < 0.5
                    let atHigh = horizontal ? abs(a.maxX - area.maxX) < 0.5 : abs(a.maxY - area.maxY) < 0.5
                    let flush = (dir == .left || dir == .up) ? atLow : atHigh
                    let where_ = "seed \(seed): \(id) \(dir) of \(ids.count) changed by \(change)"
                    if atLow && atHigh { #expect(change == 0, "\(where_)") }
                    else if flush { #expect(change < 0, "\(where_)") }
                    else { #expect(change > 0, "\(where_)") }
                }
            }
        }
    }

    /// A window touching the screen on one side moves the same divider either way, so opposite
    /// resizes cancel. One with neighbours on both sides grows both ways, so it is not covered.
    @Test(arguments: Fuzz.shards)
    func oppositeResizesCancelForEdgeWindows(shard: Int) {
        var checked = 0
        for seed in Fuzz.seeds(shard) {
            var rng = SeededRNG(seed: seed)
            let area = Fuzz.areas.randomElement(using: &rng)!
            let t = BSPTree(display: 1)
            for i in 1...Int.random(in: 2...6, using: &rng) {
                let f = LayoutEngine.computeFrames(root: t.root, area: area, innerGap: 10)
                t.insert(WinID(UInt(i)), focusedFrame: t.focused.flatMap { f[$0] })
                t.focused = t.windowIDs.randomElement(using: &rng)
            }
            for id in t.windowIDs {
                for (there, back) in [(Direction.right, Direction.left), (.left, .right), (.up, .down), (.down, .up)] {
                    let f0 = LayoutEngine.computeFrames(root: t.root, area: area, innerGap: 10)
                    let r = f0[id]!
                    let touches = there.orientation == .horizontal
                        ? (abs(r.minX - area.minX) < 0.5 || abs(r.maxX - area.maxX) < 0.5)
                        : (abs(r.minY - area.minY) < 0.5 || abs(r.maxY - area.maxY) < 0.5)
                    guard touches else { continue }
                    let before = ratios(t.root)
                    t.resize(id, direction: there, deltaPx: 20, frames: f0)
                    // Hitting the 5%/95% stop loses distance by design; start over from even.
                    if ratios(t.root).contains(where: { $0 <= 0.0501 || $0 >= 0.9499 }) { t.balance(); continue }
                    t.resize(id, direction: back, deltaPx: 20,
                             frames: LayoutEngine.computeFrames(root: t.root, area: area, innerGap: 10))
                    let drift = zip(before, ratios(t.root)).map { abs($0 - $1) }.max() ?? 0
                    #expect(drift < 1e-9, "seed \(seed): \(id) \(there) then \(back) moved a ratio by \(drift)")
                    checked += 1
                }
            }
        }
        #expect(checked > Fuzz.seedsPerShard)   // guard against a vacuous pass
    }

    /// Presets keep order, fill the area, and give equal panes up to the documented gap spread.
    @Test func presetsFillTheAreaInOrder() {
        for area in Fuzz.areas {
            for gap in [CGFloat(0), 5, 10, 20] {
                for n in 1...12 {
                    let ids = (1...n).map { WinID(UInt($0)) }
                    for preset in LayoutPreset.allCases {
                        let root = preset.build(ids)
                        #expect(root?.leafWindowIDs() == ids)
                        let f = LayoutEngine.computeFrames(root: root, area: area, innerGap: gap)
                        #expect(layoutProblems(f, area: area, gap: gap) == [], "\(preset) n=\(n) gap=\(gap)")
                    }
                }
            }
        }
    }
}

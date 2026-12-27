import Foundation
import Testing
@testable import briarWM

/// SplitMix64: tiny, seedable, and identical on every run, so a failing seed can be replayed.
struct SeededRNG: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func chance(_ p: Double) -> Bool { Double.random(in: 0..<1, using: &self) < p }
}

enum Fuzz {
    /// Seeds per shard. Small by default so `make test` stays quick; raise it for a soak run:
    /// `BRIARWM_FUZZ_SEEDS=2000 swift test --filter Property`.
    static let seedsPerShard = ProcessInfo.processInfo.environment["BRIARWM_FUZZ_SEEDS"].flatMap(Int.init) ?? 40
    static let shards = 0..<8
    /// One seed to replay with the manager's log on: `BRIARWM_FUZZ_SEED=124 swift test --filter ManagerFuzz`.
    static let only = ProcessInfo.processInfo.environment["BRIARWM_FUZZ_SEED"].flatMap(UInt64.init)
    static func seeds(_ shard: Int) -> Range<UInt64> {
        let n = UInt64(seedsPerShard), s = UInt64(shard)
        return (s * n)..<((s + 1) * n)
    }

    /// Tiling areas (menu bar and a 6px outer gap already taken off) for common displays.
    static let areas: [CGRect] = [
        CGRect(x: 6, y: 31, width: 1428, height: 863),        // 13" laptop
        CGRect(x: 6, y: 31, width: 1908, height: 1043),       // 1080p
        CGRect(x: 6, y: 31, width: 2548, height: 1403),       // 1440p
        CGRect(x: -3434, y: 31, width: 3428, height: 1403),   // ultrawide, left of the primary
        CGRect(x: 1446, y: -494, width: 1068, height: 1883),  // portrait 1080p
    ]
}

/// Structural problems in a tree: wrong parents, duplicate leaves, bad focus, bad ratios.
func structuralProblems(_ t: BSPTree) -> [String] {
    var out: [String] = []
    func walk(_ n: BSPNode) {
        guard case .split(_, let r, let a, let b) = n.kind else { return }
        if a.parent !== n { out.append("first child has the wrong parent") }
        if b.parent !== n { out.append("second child has the wrong parent") }
        if !(r > 0 && r < 1) { out.append("ratio \(r) outside (0, 1)") }
        walk(a); walk(b)
    }
    if let root = t.root {
        if root.parent != nil { out.append("root has a parent") }
        walk(root)
    }
    let ids = t.windowIDs
    if Set(ids).count != ids.count { out.append("duplicate leaves \(ids)") }
    if let f = t.focused, !ids.contains(f) { out.append("focused \(f) is not a leaf") }
    if let z = t.zoomed, !ids.contains(z) { out.append("zoomed \(z) is not a leaf") }
    if !t.away.isSubset(of: t.allWindowIDs) { out.append("away \(t.away) names windows with no leaf") }
    if !ids.isEmpty && t.focused == nil { out.append("non-empty tree has no focus") }
    return out
}

/// Exact structural equality, ratios included (`describe()` rounds them to two places).
func sameShape(_ a: BSPNode?, _ b: BSPNode?) -> Bool {
    switch (a?.kind, b?.kind) {
    case (nil, nil): return true
    case (.leaf(let x)?, .leaf(let y)?): return x == y
    case (.split(let o1, let r1, let a1, let b1)?, .split(let o2, let r2, let a2, let b2)?):
        return o1 == o2 && r1 == r2 && sameShape(a1, a2) && sameShape(b1, b2)
    default: return false
    }
}

func ratios(_ n: BSPNode?) -> [Double] {
    guard case .split(_, let r, let a, let b)? = n?.kind else { return [] }
    return [r] + ratios(a) + ratios(b)
}

func orientations(_ n: BSPNode?) -> [Orientation] {
    guard case .split(let o, _, let a, let b)? = n?.kind else { return [] }
    return [o] + orientations(a) + orientations(b)
}

/// Smallest extent any split has to divide, along its own axis. Below the inner gap the
/// layout cannot be drawn faithfully.
func tightestSplit(_ n: BSPNode?, _ rect: CGRect, _ gap: CGFloat) -> CGFloat {
    guard case .split(let o, _, let a, let b)? = n?.kind else { return .greatestFiniteMagnitude }
    let f = LayoutEngine.computeFrames(root: n, area: rect, innerGap: gap)
    func box(_ c: BSPNode) -> CGRect {
        c.leafWindowIDs().compactMap { f[$0] }.reduce(CGRect.null) { $0.union($1) }
    }
    return min(o == .horizontal ? rect.width : rect.height,
               tightestSplit(a, box(a), gap), tightestSplit(b, box(b), gap))
}

/// Problems with a computed layout: escapes the area, overlaps, short gaps, empty frames,
/// or leaves part of the area uncovered.
func layoutProblems(_ f: [WinID: CGRect], area: CGRect, gap: CGFloat) -> [String] {
    var out: [String] = []
    let e: CGFloat = 0.01
    let items = f.sorted { $0.key.rawValue < $1.key.rawValue }
    // With tiles this thin the gaps are allowed to shrink, but nothing else may give.
    let cramped = items.contains { min($0.value.width, $0.value.height) < gap }
    for (id, r) in items {
        if min(r.width, r.height) < 0 || !cramped && min(r.width, r.height) == 0 { out.append("\(id) has size \(r.size)") }
        if r.minX < area.minX - e || r.minY < area.minY - e || r.maxX > area.maxX + e || r.maxY > area.maxY + e {
            out.append("\(id) \(r) leaves the area")
        }
    }
    for i in items.indices {
        for j in items.indices where j > i {
            let a = items[i].value, b = items[j].value
            let dx = max(a.minX - b.maxX, b.minX - a.maxX), dy = max(a.minY - b.maxY, b.minY - a.maxY)
            if max(dx, dy) < (cramped ? 0 : gap) - e { out.append("\(items[i].key) and \(items[j].key) are closer than \(gap)") }
        }
    }
    // Growing every window and the area by one gap turns the layout into an exact tiling.
    let covered = items.reduce(CGFloat(0)) { $0 + ($1.value.width + gap) * ($1.value.height + gap) }
    let total = (area.width + gap) * (area.height + gap)
    if !items.isEmpty, !cramped, abs(covered - total) > total * 1e-6 { out.append("covers \(covered) of \(total)") }
    return out
}

/// True when every split gives each side a share proportional to its windows.
func sharedByWindowCount(_ node: BSPNode?) -> Bool {
    guard let node, case .split(_, let r, let a, let b) = node.kind else { return true }
    let left = Double(a.leafWindowIDs().count), right = Double(b.leafWindowIDs().count)
    return abs(r - left / (left + right)) < 1e-9 && sharedByWindowCount(a) && sharedByWindowCount(b)
}

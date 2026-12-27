import CoreGraphics
import Testing
@testable import briarWM

/// Directional focus in the layouts people actually end up with.
@Suite struct FocusDirectionTests {
    private let laptop = CGRect(x: 6, y: 31, width: 1428, height: 863)
    private let external = CGRect(x: 1446, y: 31, width: 2548, height: 1403)

    private func leaf(_ id: UInt) -> BSPNode { BSPNode(leaf: WinID(id)) }
    private func h(_ a: BSPNode, _ b: BSPNode) -> BSPNode { BSPNode(split: .horizontal, ratio: 0.5, first: a, second: b) }
    private func v(_ a: BSPNode, _ b: BSPNode) -> BSPNode { BSPNode(split: .vertical, ratio: 0.5, first: a, second: b) }
    private func frames(_ root: BSPNode?, _ area: CGRect) -> [WinID: CGRect] {
        LayoutEngine.computeFrames(root: root, area: area, innerGap: 10)
    }
    private func go(_ d: Direction, from id: UInt, _ f: [WinID: CGRect]) -> UInt? {
        BSPTree.adjacent(to: WinID(id), direction: d, frames: f)?.rawValue
    }

    /// Opening four windows: 1 fills the left half, 2 is top right, 3 and 4 share the bottom
    /// right. Left from 2 used to drop down to 3.
    @Test func fourWindowsOpenedInARow() {
        let t = BSPTree(display: 1)
        for i in 1...4 { t.insert(WinID(UInt(i)), focusedFrame: t.focused.flatMap { frames(t.root, laptop)[$0] }) }
        let f = frames(t.root, laptop)
        #expect(go(.left, from: 2, f) == 1)
        #expect(go(.down, from: 2, f) == 3)
        #expect(go(.left, from: 4, f) == 3)
        #expect(go(.left, from: 3, f) == 1)
        #expect(go(.up, from: 4, f) == 2)
    }

    @Test func fullWidthWindowReachesTheNextMonitor() {
        let f = frames(v(leaf(1), h(leaf(2), leaf(3))), laptop)
            .merging(frames(leaf(11), external)) { a, _ in a }
        #expect(go(.right, from: 1, f) == 11)
        #expect(go(.right, from: 2, f) == 3)
        #expect(go(.right, from: 3, f) == 11)
    }

    /// A monitor mounted higher or lower than this one still counts as beside it.
    @Test func monitorWithNoSharedHeightIsStillReachable() {
        let f = frames(leaf(1), laptop).merging(frames(leaf(11), external.offsetBy(dx: 0, dy: 2000))) { a, _ in a }
        #expect(go(.right, from: 1, f) == 11)
    }

    @Test func nothingThereMeansNoMove() {
        let f = frames(h(leaf(1), v(leaf(2), leaf(3))), laptop)
        #expect(go(.up, from: 1, f) == nil)
        #expect(go(.right, from: 2, f) == nil)
    }

    /// Two equal neighbours used to be picked by dictionary order, which changes per launch.
    @Test func tiesGoToTheTopWindowEveryTime() {
        let f = frames(h(leaf(1), v(leaf(2), leaf(3))), CGRect(x: 6, y: 6, width: 1908, height: 1068))
        var copies: [[WinID: CGRect]] = []
        for _ in 0..<200 { copies.append(Dictionary(uniqueKeysWithValues: f.map { ($0.key, $0.value) })) }
        #expect(Set(copies.map { go(.right, from: 1, $0) }) == [2])
    }

    @Test func balanceGivesEveryWindowTheSameArea() {
        let t = BSPTree(display: 1)
        t.root = h(leaf(1), v(leaf(2), leaf(3)))
        t.balance()
        let areas = LayoutEngine.computeFrames(root: t.root, area: CGRect(x: 0, y: 0, width: 1200, height: 900), innerGap: 0)
            .values.map { $0.width * $0.height }
        #expect(areas.allSatisfy { abs($0 - 360_000) < 1000 })
    }

    @Test(arguments: [0.0, 5.0, -1.0, .infinity, .nan])
    func badRatiosStillGiveUsableWindows(ratio: Double) {
        let t = BSPTree(display: 1)
        t.insert(WinID(1))
        t.insert(WinID(2), focusedFrame: laptop, ratio: ratio)
        #expect(frames(t.root, laptop).values.allSatisfy { $0.width > 50 && laptop.contains($0) })
    }
}

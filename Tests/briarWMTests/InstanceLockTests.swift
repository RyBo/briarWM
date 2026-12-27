import Foundation
import Testing
@testable import briarWM

@Suite struct InstanceLockTests {
    private let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("briarWM-lock-\(UUID().uuidString)/briarWM.lock")

    @Test func secondCopyIsRefusedUntilTheFirstEnds() {
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var first = InstanceLock.acquire(at: url, timeout: 0)
        #expect(first != nil)
        #expect(InstanceLock.acquire(at: url, timeout: 0) == nil)
        first = nil
        #expect(InstanceLock.acquire(at: url, timeout: 0) != nil)
    }
}

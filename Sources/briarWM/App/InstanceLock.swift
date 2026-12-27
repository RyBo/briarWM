import Foundation

/// Held for the life of the process so only one briarWM runs at a time. The kernel drops the
/// lock when the process ends, however it ends, so there is never a stale lock to clean up.
final class InstanceLock {
    private let fd: Int32

    private init(fd: Int32) { self.fd = fd }
    deinit { close(fd) }

    static var defaultURL: URL {
        LayoutStore.baseDirectory.appendingPathComponent("briarWM.lock")
    }

    /// nil when another copy holds the lock. `restart` starts the new copy just before the old
    /// one exits, so keep trying for `timeout` seconds first.
    static func acquire(at url: URL = defaultURL, timeout: TimeInterval = 5) -> InstanceLock? {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard Date() < deadline else { close(fd); return nil }
            usleep(100_000)
        }
        return InstanceLock(fd: fd)
    }
}

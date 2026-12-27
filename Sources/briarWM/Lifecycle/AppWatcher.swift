import AppKit

/// Bridges NSWorkspace / NSApplication notifications into the WindowManager:
/// app launch/terminate, Space switches, and display reconfiguration.
final class AppWatcher {
    private unowned let manager: WindowManager
    private var tokens: [NSObjectProtocol] = []
    private var pollTimer: Timer?

    init(manager: WindowManager) { self.manager = manager }

    func start() {
        let ws = NSWorkspace.shared.notificationCenter

        tokens.append(ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification,
                                     object: nil, queue: .main) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.manager.addApp(pid: app.processIdentifier)
            }
        })

        tokens.append(ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                     object: nil, queue: .main) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.manager.removeApp(pid: app.processIdentifier)
            }
        })

        // Desktop switch: reconcile each window's tree against its real Space, then
        // retile the now-visible desktops (closes the source gap, sizes the destination).
        // This is a genuine user-facing Space switch, so assert focus onto the now-visible
        // desktop (moveFocus: true) — unlike the poll/app-activation reconciles below.
        tokens.append(ws.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                     object: nil, queue: .main) { [weak self] _ in
            self?.manager.reconcileSpaces(moveFocus: true)
        })

        tokens.append(ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                     object: nil, queue: .main) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.manager.appCameToFront(pid: app.processIdentifier, isRegular: app.activationPolicy == .regular)
            }
        })

        // Monitors, wake and unlock all end in the same place. They come in bursts, and none
        // of them says when macOS is done, so the manager waits for them to go quiet.
        // `screenIsLocked`/`screenIsUnlocked` are private-but-stable distributed notifications.
        let distributed = DistributedNotificationCenter.default()
        let unsettling: [(NotificationCenter, Notification.Name, String)] = [
            (.default, NSApplication.didChangeScreenParametersNotification, "display change"),
            (ws, NSWorkspace.didWakeNotification, "wake"),
            (ws, NSWorkspace.screensDidWakeNotification, "display wake"),
            (ws, NSWorkspace.sessionDidBecomeActiveNotification, "user switched back"),
            (distributed, Notification.Name("com.apple.screenIsUnlocked"), "unlock"),
        ]
        for (center, name, reason) in unsettling {
            tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.manager.settleSoon(reason)
            })
        }
        // The notification above comes after macOS has begun moving windows off a monitor. This
        // one comes first.
        CGDisplayRegisterReconfigurationCallback(Self.displayWillChange, Unmanaged.passUnretained(self).toOpaque())

        // Between lid close and actual sleep the poll can still fire, and every liveness signal
        // (AX exists, CGS window id, Space membership) reads "gone" for windows that are fine.
        // The same goes for the lock screen and another user's session.
        let darkening: [(NotificationCenter, Notification.Name)] = [
            (ws, NSWorkspace.screensDidSleepNotification),
            (ws, NSWorkspace.willSleepNotification),
            (ws, NSWorkspace.sessionDidResignActiveNotification),
            (distributed, Notification.Name("com.apple.screenIsLocked")),
        ]
        for (center, name) in darkening {
            tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.manager.displaysWillSleep()
            })
        }

        // Backstop: a Mission Control *drag-to-thumbnail* that doesn't switch the active
        // Space fires neither an AX nor a Space-change notification, so the source gap
        // would otherwise linger. Poll to catch it (`space_poll_interval: 0` disables;
        // takes effect on restart). Idle ticks early-out on a window-server fingerprint.
        let interval = manager.config.layout.spacePollInterval
        if interval > 0 {
            pollTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                self?.manager.pollReconcile()
            }
        }
    }

    private static let displayWillChange: CGDisplayReconfigurationCallBack = { _, flags, refcon in
        guard flags.contains(.beginConfigurationFlag), let refcon else { return }
        let watcher = Unmanaged<AppWatcher>.fromOpaque(refcon).takeUnretainedValue()
        if Thread.isMainThread {
            watcher.manager.settleSoon("display change")
        } else {
            DispatchQueue.main.async { watcher.manager.settleSoon("display change") }
        }
    }

    deinit {
        pollTimer?.invalidate()
        CGDisplayRemoveReconfigurationCallback(Self.displayWillChange, Unmanaged.passUnretained(self).toOpaque())
        // Tokens span three centers (workspace, default, distributed); removing a token
        // from a center that doesn't hold it is a harmless no-op, so clear all three.
        let ws = NSWorkspace.shared.notificationCenter
        tokens.forEach {
            ws.removeObserver($0)
            NotificationCenter.default.removeObserver($0)
            DistributedNotificationCenter.default().removeObserver($0)
        }
    }
}

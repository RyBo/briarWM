import ApplicationServices

/// Receives high-level AX events. The WindowManager implements this.
protocol AXEventSink: AnyObject {
    func windowCreated(_ element: AXUIElement, pid: pid_t)
    func windowDestroyed(_ element: AXUIElement, pid: pid_t)
    func windowMinimized(_ element: AXUIElement, pid: pid_t)
    func windowDeminimized(_ element: AXUIElement, pid: pid_t)
    func focusChanged(pid: pid_t)
    func windowMovedOrResized(_ element: AXUIElement, pid: pid_t)
    func appActivated(pid: pid_t)
    func appHidden(pid: pid_t)
    func appShown(pid: pid_t)
}

/// Wraps one running application's AX element and its AXObserver. Translates raw
/// AX notifications into `AXEventSink` calls on the main run loop.
final class AXApplication {
    let pid: pid_t
    let element: AXUIElement
    private weak var sink: AXEventSink?
    private var observer: AXObserver?

    init(pid: pid_t, sink: AXEventSink) {
        self.pid = pid
        self.element = AXUIElementCreateApplication(pid)
        self.sink = sink
    }

    func windows() -> [AXUIElement] {
        AXClient.elements(element, kAXWindowsAttribute as String)
    }

    func focusedWindow() -> AXUIElement? { Self.focusedWindow(of: element) }

    static func focusedWindow(of app: AXUIElement) -> AXUIElement? {
        guard var window = AXClient.element(app, kAXFocusedWindowAttribute as String) else { return nil }
        // A sheet belongs to the window it hangs from, and can have a sheet of its own.
        for _ in 0..<3 {
            guard AXClient.string(window, kAXRoleAttribute as String) == (kAXSheetRole as String),
                  let parent = AXClient.element(window, kAXParentAttribute as String) else { break }
            window = parent
        }
        return window
    }

    var isHidden: Bool { AXClient.bool(element, kAXHiddenAttribute as String) ?? false }

    /// Subscribe to the app's notifications. False when it isn't ready to accept them, which
    /// is common right after launch. Call again to complete the set.
    func start() -> Bool {
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon = refcon else { return }
            Unmanaged<AXApplication>.fromOpaque(refcon).takeUnretainedValue()
                .handle(notification as String, element)
        }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        if observer == nil {
            var obs: AXObserver?
            guard AXObserverCreate(pid, callback, &obs) == .success, let obs else { return false }
            observer = obs
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        }
        guard let obs = observer else { return false }
        var complete = true
        for note in Self.appNotifications {
            switch AXObserverAddNotification(obs, element, note as CFString, refcon) {
            // Some apps don't offer every notification, and asking again won't change that.
            case .success, .notificationAlreadyRegistered, .notificationUnsupported: break
            default: complete = false
            }
        }
        for window in windows() {
            addWindowNotifications(window, refcon: refcon)
        }
        return complete
    }

    func stop() {
        guard let obs = observer else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        observer = nil
    }

    /// Attach the per-window notifications (destroyed / moved / resized) to a window adopted
    /// after `start()` — e.g. one discovered when its Space became active. Safe to call once
    /// per window; AX ignores duplicate registrations.
    func observe(window element: AXUIElement) {
        guard observer != nil else { return }
        addWindowNotifications(element, refcon: Unmanaged.passUnretained(self).toOpaque())
    }

    private func addWindowNotifications(_ window: AXUIElement, refcon: UnsafeMutableRawPointer) {
        guard let obs = observer else { return }
        for note in Self.windowNotifications {
            AXObserverAddNotification(obs, window, note as CFString, refcon)
        }
    }

    private func handle(_ notification: String, _ element: AXUIElement) {
        switch notification {
        case kAXWindowCreatedNotification:
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            addWindowNotifications(element, refcon: refcon)
            sink?.windowCreated(element, pid: pid)
        case kAXUIElementDestroyedNotification:
            sink?.windowDestroyed(element, pid: pid)
        case kAXWindowMiniaturizedNotification:
            sink?.windowMinimized(element, pid: pid)
        case kAXWindowDeminiaturizedNotification:
            sink?.windowDeminimized(element, pid: pid)
        case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification:
            sink?.focusChanged(pid: pid)
        case kAXWindowMovedNotification, kAXWindowResizedNotification:
            sink?.windowMovedOrResized(element, pid: pid)
        case kAXApplicationActivatedNotification:
            sink?.appActivated(pid: pid)
        case kAXApplicationHiddenNotification:
            sink?.appHidden(pid: pid)
        case kAXApplicationShownNotification:
            sink?.appShown(pid: pid)
        default:
            break
        }
    }

    private static let appNotifications: [String] = [
        kAXWindowCreatedNotification,
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification,
        kAXApplicationActivatedNotification,
        kAXApplicationHiddenNotification,
        kAXApplicationShownNotification,
    ]
    private static let windowNotifications: [String] = [
        kAXUIElementDestroyedNotification,
        kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
        kAXWindowMovedNotification,
        kAXWindowResizedNotification,
    ]
}

import ApplicationServices
import Foundation
import Testing
@testable import briarWM

/// A simulated Mac: monitors, macOS desktops, apps and windows that the real `WindowManager`
/// drives through the same calls it makes on a live system. Nothing here touches the screen.
///
/// Like macOS, it reports window moves and focus changes back as notifications, but only when
/// `pump()` runs, because the real ones arrive on a later turn of the run loop.
final class FakeMac: @unchecked Sendable {

    final class Window {
        let element: AXUIElement
        let id: CGWindowID
        unowned let app: App
        var frame: CGRect
        var title = "window"
        var subrole: String = kAXStandardWindowSubrole as String
        var resizable = true
        var minimized = false
        var fullscreen = false
        var minSize = CGSize(width: 1, height: 1)
        /// A save panel or the like. The app then calls that its focused window.
        var sheet: AXUIElement?
        /// 0 = on no desktop, like a tab behind the front one.
        var space: SpaceID = 0
        var closed = false
        init(element: AXUIElement, id: CGWindowID, app: App, frame: CGRect) {
            self.element = element; self.id = id; self.app = app; self.frame = frame
        }
    }

    final class App {
        let pid: pid_t
        let element: AXUIElement
        var windows: [Window] = []
        weak var focused: Window?
        var hidden = false
        /// Beachballing: answers nothing.
        var hung = false
        init(pid: pid_t) { self.pid = pid; element = AXUIElementCreateApplication(pid) }
    }

    struct Monitor {
        let id: DisplayID
        let uuid: String
        /// Cocoa coordinates, like NSScreen.
        var frame: CGRect
        var spaces: [SpaceInfo]
        var current: SpaceID { didSet { if spaces.contains(SpaceInfo(id: current, type: 0)) { desktop = current } } }
        /// The macOS desktop it shows, or that a fullscreen window covers.
        var desktop: SpaceID
    }

    static let menuBar: CGFloat = 25

    var monitors: [Monitor]
    var apps: [App] = []
    var frontmost: App?
    var asleep = false
    var locked = false
    private var clock = Date(timeIntervalSince1970: 1_000_000)
    private var timers: [Int: (due: Date, action: (WindowManager) -> Void)] = [:]
    private var nextTimer = 0
    var mouse = CGPoint(x: -99_999, y: -99_999)
    /// The desktop briarWM made active itself by taking the keyboard.
    var nothingFocused = false
    /// How long macOS takes to carry out the next focus change briarWM asks for.
    var focusDelay: () -> TimeInterval = { 0 }
    /// The list of windows on screen lags behind. This is what it still says, if set.
    var staleList: [CGWindowID: CGRect]?
    /// Calls the window manager made, for tests that care how much work it does.
    var axReads = 0
    var frameWrites = 0
    var desktopSwitches = 0
    private(set) var finder: App?
    private var pending: [(WindowManager) -> Void] = []
    private var nextPid: pid_t = 900_001
    private var nextWindow: CGWindowID = 5_000_001
    private var nextSpace: SpaceID = 70_000

    init(monitors count: Int = 1) {
        monitors = []
        for i in 0..<count {
            nextSpace += 2
            let frame = CGRect(x: CGFloat(i) * 1600, y: 0, width: 1600, height: 1000)
            monitors.append(Monitor(id: DisplayID(800_001 + i), uuid: "MONITOR-\(i)", frame: frame,
                                    spaces: [SpaceInfo(id: nextSpace, type: 0), SpaceInfo(id: nextSpace + 1, type: 0)],
                                    current: nextSpace, desktop: nextSpace))
        }
    }

    // MARK: Building a manager

    /// The simulated apps have no process behind them, which the manager would log for each one.
    private static let quietLog: Void = Log.setLevel(Fuzz.only == nil ? .critical : .debug)

    /// Run `body` with a manager that sees only this Mac, once with briarWM's own workspaces and
    /// once following macOS desktops, unless the test is about one of them.
    static func run(monitors: Int = 1, config: Config = Config(), only mode: WorkspaceMode? = nil,
                    _ body: (FakeMac, WindowManager) throws -> Void) rethrows {
        for mode in mode.map({ [$0] }) ?? [.own, .macos] {
            var config = config
            config.workspaces = mode.rawValue
            try runOnce(monitors: monitors, config: config, body)
        }
    }

    private static func runOnce(monitors: Int, config: Config, _ body: (FakeMac, WindowManager) throws -> Void) rethrows {
        _ = quietLog
        let mac = FakeMac(monitors: monitors)
        // Saved layouts go to a scratch folder, never to the real one of whoever runs the tests.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("briarWM-fake-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try LayoutStore.$baseDirectory.withValue(dir) {
            try AXClient.$backend.withValue(mac) {
                let wm = mac.makeManager(config)
                defer { wm.layoutSaveTimer?.invalidate() }
                try body(mac, wm)
            }
        }
    }

    /// Quit briarWM and start it again, as the `restart` command does. After a crash nobody puts
    /// the hidden windows back first.
    func restart(_ wm: WindowManager, crashed: Bool = false) -> WindowManager {
        wm.saveLayoutNow()
        if !crashed { wm.showAllWindows() }
        pending = []
        timers = [:]
        let next = makeManager(wm.config)
        next.takeOver(apps: apps.map(\.pid))
        next.layoutSaveTimer?.invalidate()
        pump(next)
        return next
    }

    func makeManager(_ config: Config = Config()) -> WindowManager {
        let wm = WindowManager(config: config,
                               screens: ScreenManager(read: { self.screens }, isAsleep: { _ in self.asleep },
                                                      isLocked: { self.locked }),
                               spaces: FakeSpaces(self))
        wm.frontmostPID = { self.nothingFocused ? getpid() : self.frontmost?.pid }
        wm.mouseLocation = { self.mouse }
        wm.now = { self.clock }
        wm.after = { delay, action in
            let id = self.schedule(delay) { _ in action() }
            return { self.timers.removeValue(forKey: id) }
        }
        wm.refreshActiveSpaces()
        for d in wm.screens.displayIDs { wm.ensureTree(space: wm.activeSpace[d]!, display: d) }
        return wm
    }

    @discardableResult
    private func schedule(_ delay: TimeInterval, _ action: @escaping (WindowManager) -> Void) -> Int {
        nextTimer += 1
        timers[nextTimer] = (clock.addingTimeInterval(delay), action)
        return nextTimer
    }

    var screens: [ScreenInfo] {
        monitors.map { m in
            var visible = m.frame
            visible.size.height -= Self.menuBar
            return ScreenInfo(displayID: m.id, frame: m.frame, visibleFrame: visible, uuid: m.uuid)
        }
    }

    // MARK: Things a user or an app does

    func launch(_ wm: WindowManager) -> App {
        let app = App(pid: nextPid)
        nextPid += 1
        apps.append(app)
        wm.addApp(pid: app.pid)
        return app
    }

    /// Open a window and bring it to the front, unless it's opened in the background.
    @discardableResult
    func open(_ app: App, _ wm: WindowManager, on monitor: Int = 0, frame: CGRect? = nil,
              front: Bool = true, setup: (Window) -> Void = { _ in }) -> Window {
        // Opening a window from a fullscreen app leads back to the desktop behind it.
        if front {
            showDesktop(monitors[monitor].desktop, on: monitor)
            pump(wm)
        }
        let m = monitors[monitor]
        let w = Window(element: AXUIElementCreateApplication(nextPid), id: nextWindow, app: app,
                       frame: frame ?? CGRect(x: m.frame.minX + 200, y: 200, width: 600, height: 400))
        nextPid += 1
        nextWindow += 1
        w.space = m.desktop
        setup(w)
        app.windows.append(w)
        if front { bringToFront(w) }
        wm.windowCreated(w.element, pid: app.pid)
        if front { wm.appActivated(pid: app.pid) }
        pump(wm)
        return w
    }

    /// One app with one window: the usual case.
    func openApp(_ wm: WindowManager, on monitor: Int = 0) -> Window { open(launch(wm), wm, on: monitor) }

    func click(_ w: Window, _ wm: WindowManager) {
        bringToFront(w)
        wm.appActivated(pid: w.app.pid)
        pump(wm)
    }

    /// Click the desktop picture: Finder comes to the front without a window.
    func clickWallpaper(_ monitor: Int, _ wm: WindowManager) {
        let finder = self.finder ?? launch(wm)
        self.finder = finder
        nothingFocused = false
        frontmost = finder
        mouse = CGPoint(x: monitors[monitor].frame.midX, y: monitors[monitor].frame.midY)
        wm.appActivated(pid: finder.pid)
        pump(wm)
    }

    /// Close a window. Like macOS, the app then focuses another window of its own, if any.
    func close(_ w: Window, _ wm: WindowManager) {
        w.closed = true
        w.app.windows.removeAll { $0 === w }
        focusNext(after: w)
        wm.windowDestroyed(w.element, pid: w.app.pid)
        pump(wm)
    }

    private func focusNext(after w: Window) {
        guard w.app.focused === w else { return }
        w.app.focused = w.app.windows.last { !$0.minimized }
        if w.app.focused != nil { pending.append { $0.focusChanged(pid: w.app.pid) } }
    }

    func minimize(_ w: Window, _ wm: WindowManager) {
        w.minimized = true
        focusNext(after: w)
        wm.windowMinimized(w.element, pid: w.app.pid)
        pump(wm)
    }

    func unminimize(_ w: Window, _ wm: WindowManager) {
        w.minimized = false
        w.space = monitors[monitorIndex(of: w)].desktop     // it opens on the desktop you're on
        bringToFront(w)
        wm.windowDeminimized(w.element, pid: w.app.pid)
        pump(wm)
    }

    func quit(_ app: App, _ wm: WindowManager) {
        app.windows.forEach { $0.closed = true }
        app.windows = []
        apps.removeAll { $0 === app }
        if frontmost === app { frontmost = nil }
        wm.removeApp(pid: app.pid)
        pump(wm)
    }

    /// Green button: the window moves to a new desktop of its own and that desktop is shown.
    func enterFullscreen(_ w: Window, _ wm: WindowManager) {
        let i = monitorIndex(of: w)
        nextSpace += 2
        monitors[i].spaces.append(SpaceInfo(id: nextSpace, type: SpaceInfo.fullscreenType))
        monitors[i].current = nextSpace
        w.fullscreen = true
        w.space = nextSpace
        w.frame = cocoaToAX(monitors[i].frame)
        bringToFront(w)
        wm.reconcileSpaces(moveFocus: true)
        pump(wm)
    }

    func leaveFullscreen(_ w: Window, _ wm: WindowManager) {
        let i = monitors.firstIndex { $0.spaces.contains { $0.id == w.space } }!
        monitors[i].spaces.removeAll { $0.id == w.space }
        monitors[i].current = monitors[i].spaces[0].id
        let gone = w.space
        for other in windows where other.space == gone { other.space = monitors[i].current }
        w.fullscreen = false
        bringToFront(w)
        wm.reconcileSpaces(moveFocus: true)
        pump(wm)
    }

    /// Ctrl+arrows: show another macOS desktop.
    func switchDesktop(_ monitor: Int, to index: Int, _ wm: WindowManager) {
        monitors[monitor].current = monitors[monitor].spaces[index].id
        wm.reconcileSpaces(moveFocus: true)
        pump(wm)
    }

    /// macOS announces a desktop switch when it has happened, also one it made to show a window.
    func showDesktop(_ space: SpaceID, on monitor: Int) {
        guard monitors[monitor].current != space else { return }
        monitors[monitor].current = space
        pending.append { $0.reconcileSpaces(moveFocus: true) }
    }

    /// Unplug a monitor. macOS moves its windows onto the first one left. Announces nothing, so
    /// a test can choose which notifications arrive and when.
    func unplug(_ monitor: Int) -> Monitor {
        let gone = monitors.remove(at: monitor)
        let lost = Set(gone.spaces.map(\.id))
        for w in windows where lost.contains(w.space) {
            w.space = monitors[0].current
            w.frame.origin = CGPoint(x: monitors[0].frame.minX + 40, y: 60)
            moved(w)
        }
        return gone
    }

    func plug(_ monitor: Monitor) { monitors.append(monitor) }

    /// The burst of notifications a change of monitors causes, and the quiet after it.
    func announceDisplayChange(_ wm: WindowManager) {
        for _ in 0..<4 {
            wm.settleSoon("test")
            advance(0.3, wm)
        }
        advance(2, wm)
    }

    // MARK: Looking at the result

    var windows: [Window] { apps.flatMap(\.windows) }

    /// On screen, as macOS counts it: on a visible desktop, not minimized or hidden.
    func isOnScreen(_ w: Window) -> Bool {
        !w.closed && !w.minimized && !w.app.hidden && monitors.contains { $0.current == w.space }
    }

    var windowList: [CGWindowID: CGRect] {
        Dictionary(uniqueKeysWithValues: windows.filter(isOnScreen).map { ($0.id, $0.frame) })
    }

    /// Whether a person could find it: on screen, and not just by its edge.
    func isSeen(_ w: Window) -> Bool { isOnScreen(w) && !Geometry.isOutOfSight(w.frame, monitors: monitors.map { cocoaToAX($0.frame) }) }

    /// The window that gets what the user types.
    var keyWindow: Window? { nothingFocused ? nil : frontmost?.focused }

    func tilingArea(_ wm: WindowManager, _ monitor: Int = 0) -> CGRect {
        wm.screens.tilingAreaAX(for: wm.screens.screen(for: monitors[monitor].id)!, outerGap: wm.config.gaps.outer)
    }

    // MARK: Plumbing

    /// Deliver queued notifications, and the ones those cause, until everything is quiet.
    func pump(_ wm: WindowManager) {
        var rounds = 0
        while !pending.isEmpty {
            rounds += 1
            if rounds > 50 {
                Issue.record("notifications never settle: the manager keeps reacting to its own changes")
                pending = []
                return
            }
            let batch = pending
            pending = []
            batch.forEach { $0(wm) }
        }
    }

    /// Let time pass, running whatever falls due.
    func advance(_ seconds: TimeInterval, _ wm: WindowManager) {
        let end = clock.addingTimeInterval(seconds)
        while let next = timers.min(by: { ($0.value.due, $0.key) < ($1.value.due, $1.key) }), next.value.due <= end {
            timers.removeValue(forKey: next.key)
            clock = max(clock, next.value.due)
            next.value.action(wm)
            pump(wm)
        }
        clock = end
    }

    func bringToFront(_ w: Window) {
        if let i = monitors.firstIndex(where: { $0.spaces.contains { $0.id == w.space } }) { showDesktop(w.space, on: i) }
        nothingFocused = false
        frontmost = w.app
        w.app.focused = w
        w.app.hidden = false
    }

    /// briarWM asked for the keyboard to go to `w`, or to nobody. macOS does that when it gets
    /// around to it, and then says so.
    fileprivate func requestFocus(_ w: Window?) {
        let delay = focusDelay()
        let carryOut = { [unowned self] in
            let before = (nothingFocused ? nil : frontmost, keyWindow)
            if let w {
                guard !w.closed else { return }
                bringToFront(w)
                if before.0 !== w.app {
                    pending.append { $0.appCameToFront(pid: w.app.pid, isRegular: true) }
                } else if before.1 !== w {
                    pending.append { $0.focusChanged(pid: w.app.pid) }
                }
            } else {
                nothingFocused = true
                pending.append { $0.appCameToFront(pid: getpid(), isRegular: false) }
            }
        }
        if delay > 0 { schedule(delay) { _ in carryOut() } } else { carryOut() }
    }

    private func cocoaToAX(_ r: CGRect) -> CGRect { Geometry.cocoaToAX(r, primaryHeight: monitors[0].frame.height) }

    /// macOS doesn't let a title bar go below the bottom of the screen the window is (closest) to.
    private func keepTitleBarOnScreen(_ w: Window) {
        let frames = monitors.map { cocoaToAX($0.frame) }
        let beside = frames.min { a, b in
            func gap(_ m: CGRect) -> CGFloat { max(m.minX - w.frame.maxX, w.frame.minX - m.maxX, m.minY - w.frame.minY, w.frame.minY - m.maxY) }
            return gap(a) < gap(b)
        }!
        w.frame.origin.y = min(w.frame.minY, beside.maxY - Self.titleBar)
    }
    private static let titleBar: CGFloat = 28
    func lowestTitleBar(_ monitor: Int) -> CGFloat { cocoaToAX(monitors[monitor].frame).maxY - Self.titleBar }

    private func monitorIndex(of w: Window) -> Int {
        monitors.firstIndex { m in m.spaces.contains { $0.id == w.space } } ?? 0
    }

    private func window(_ e: AXUIElement) -> Window? { windows.first { CFEqual($0.element, e) } }
    private func app(_ e: AXUIElement) -> App? { apps.first { CFEqual($0.element, e) } }

    /// A window belongs to the desktop of the monitor most of it is on, even if that's one pixel.
    private func moved(_ w: Window) {
        guard !w.fullscreen else { return }
        func share(_ m: Monitor) -> CGFloat {
            let part = cocoaToAX(m.frame).intersection(w.frame)
            return part.isNull ? 0 : part.width * part.height
        }
        if let m = monitors.max(by: { share($0) < share($1) }), share(m) > 0, !m.spaces.contains(where: { $0.id == w.space }) {
            w.space = m.current
        }
        pending.append { $0.windowMovedOrResized(w.element, pid: w.app.pid) }
    }
}

extension FakeMac: AXBackend {
    func copy(_ element: AXUIElement, _ attribute: String) -> (error: AXError, value: CFTypeRef?) {
        axReads += 1
        if (app(element) ?? window(element)?.app)?.hung ?? false { return (.cannotComplete, nil) }
        if let app = app(element) {
            switch attribute {
            case kAXWindowsAttribute:
                // Apps list only the windows of the visible desktops.
                return (.success, app.windows.filter { w in w.minimized || monitors.contains { $0.current == w.space } }
                    .map(\.element) as CFArray)
            case kAXFocusedWindowAttribute:
                guard let w = app.focused, !w.closed else { return (.noValue, nil) }
                return (.success, w.sheet ?? w.element)
            case kAXHiddenAttribute: return (.success, app.hidden as CFBoolean)
            default: return (.attributeUnsupported, nil)
            }
        }
        if let owner = windows.first(where: { $0.sheet.map { CFEqual($0, element) } ?? false }) {
            switch attribute {
            case kAXRoleAttribute:   return (.success, kAXSheetRole as CFString)
            case kAXParentAttribute: return (.success, owner.element)
            default: return (.attributeUnsupported, nil)
            }
        }
        guard let w = window(element) else { return (.invalidUIElement, nil) }
        switch attribute {
        case kAXTitleAttribute:    return (.success, w.title as CFString)
        case kAXRoleAttribute:     return (.success, kAXWindowRole as CFString)
        case kAXSubroleAttribute:  return (.success, w.subrole as CFString)
        case kAXMinimizedAttribute: return (.success, w.minimized as CFBoolean)
        case "AXFullScreen":       return (.success, w.fullscreen as CFBoolean)
        case kAXCloseButtonAttribute: return (.success, w.element)
        default: return (.attributeUnsupported, nil)
        }
    }

    func frame(_ element: AXUIElement) -> CGRect? {
        axReads += 1
        guard let w = window(element), !w.app.hung else { return nil }
        return w.frame
    }

    func set(_ element: AXUIElement, _ attribute: String, _ value: CFTypeRef) -> AXError {
        guard let w = window(element) else { return .invalidUIElement }
        if w.app.hung { return .cannotComplete }
        let before = w.frame
        switch attribute {
        case kAXPositionAttribute:
            frameWrites += 1
            AXValueGetValue(value as! AXValue, .cgPoint, &w.frame.origin)
            keepTitleBarOnScreen(w)
        case kAXSizeAttribute:
            frameWrites += 1
            var s = CGSize.zero
            AXValueGetValue(value as! AXValue, .cgSize, &s)
            w.frame.size = CGSize(width: max(s.width, w.minSize.width), height: max(s.height, w.minSize.height))
        case kAXMainAttribute, kAXFocusedAttribute:
            if focusDelay() == 0 { w.app.focused = w }
        default: return .attributeUnsupported
        }
        if w.frame != before { moved(w) }
        return .success
    }

    func isSettable(_ element: AXUIElement, _ attribute: String) -> Bool { window(element)?.resizable ?? false }

    func perform(_ element: AXUIElement, _ action: String) -> AXError {
        guard let w = window(element) else { return .invalidUIElement }
        if action == kAXPressAction as String { pending.append { self.close(w, $0) } }   // its close button
        return .success
    }
}

/// The window server side of `FakeMac`.
final class FakeSpaces: SpacesManager {
    private unowned let mac: FakeMac
    init(_ mac: FakeMac) { self.mac = mac; super.init() }

    override var isAvailable: Bool { true }
    override var canIdentifyWindows: Bool { true }

    override func cgWindowID(for element: AXUIElement) -> CGWindowID? {
        mac.windows.first { CFEqual($0.element, element) }?.id
    }
    override func spaceIDs(for windowID: CGWindowID) -> [SpaceID] {
        mac.windows.first { $0.id == windowID }.map { $0.space == 0 ? [] : [$0.space] } ?? []
    }
    override func displayLayout() -> [DisplaySpaces] {
        mac.monitors.map { DisplaySpaces(displayUUID: $0.uuid, displayID: $0.id, currentSpace: $0.current, spaces: $0.spaces) }
    }
    override func onscreenWindows() -> WindowServerSnapshot? {
        WindowServerSnapshot(windows: mac.staleList ?? mac.windowList)
    }
    override func moveWindow(_ windowID: CGWindowID, toSpace space: SpaceID) {}     // macOS 14.5+ ignores it
    override func setCurrentSpace(_ space: SpaceID, onDisplayUUID uuid: String) {
        mac.desktopSwitches += 1
        guard let i = mac.monitors.firstIndex(where: { $0.uuid == uuid }) else { return }
        mac.showDesktop(space, on: i)
    }
    override func raiseAndFocus(_ element: AXUIElement, pid: pid_t) -> Bool {
        guard let w = mac.windows.first(where: { CFEqual($0.element, element) }) else { return false }
        mac.requestFocus(w)
        return true
    }
    override func focusSelf() { mac.requestFocus(nil) }
}

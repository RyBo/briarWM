import AppKit

/// Menu-bar presence: shows the workspace in use, the active mode and config errors, and holds
/// the few commands that need no keyboard.
final class StatusItemController: NSObject, NSMenuDelegate {
    private let item: NSStatusItem
    private unowned let manager: WindowManager
    private let errorItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
    private var mode: String?
    private var configError: String?
    private var sticky = StickyState()
    private var workspace: Int?
    /// The workspace items and the line under them, made anew each time the menu opens.
    private var workspaceItems: [NSMenuItem] = []

    init(manager: WindowManager) {
        self.manager = manager
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        item.button?.image = Self.icon
        item.button?.imagePosition = .imageLeading

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        menu.addItem(disabled(NSMenuItem(title: ["briarWM", version].compactMap { $0 }.joined(separator: " "),
                                         action: nil, keyEquivalent: "")))
        errorItem.isHidden = true
        menu.addItem(disabled(errorItem))
        menu.addItem(.separator())
        menu.addItem(command("Edit Config…", #selector(editConfig), ","))
        menu.addItem(command("Reload Config", #selector(reload), "r"))
        menu.addItem(command("Show Log", #selector(showLog)))
        menu.addItem(.separator())
        if LoginItem.isSupported {
            loginItem.target = self
            menu.addItem(loginItem)
        }
        menu.addItem(command("Quit briarWM", #selector(quit), "q"))
        item.menu = menu

        manager.onModeChanged = { [weak self] mode in
            self?.mode = mode
            self?.refresh()
        }
        manager.onConfigError = { [weak self] message in
            self?.showConfigError(message)
        }
        manager.onStickyStateChanged = { [weak self] state in
            self?.sticky = state
            self?.refresh()
        }
        manager.onWorkspaceChanged = { [weak self] number in
            self?.workspace = number
            self?.refresh()
        }
        // Seed from the current state: this controller is built after `manager.start()`, so a
        // launch-time push (e.g. a persisted workspace-float restore) fired into a nil closure.
        sticky = manager.currentStickyState()
        workspace = manager.currentWorkspaceNumber
        refresh()
    }

    /// Show a config load failure in the menu bar (first line in the menu, full error in
    /// the tooltip), or clear it (`message == nil`) once a reload succeeds.
    func showConfigError(_ message: String?) {
        configError = message
        let firstLine = message?.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
        errorItem.isHidden = message == nil
        errorItem.title = "⚠︎ Config error: \(firstLine)"
        refresh()
    }

    /// The login item can be changed in System Settings, so read it each time the menu opens.
    func menuNeedsUpdate(_ menu: NSMenu) {
        loginItem.state = LoginItem.isEnabled ? .on : .off
        workspaceItems.forEach(menu.removeItem)
        workspaceItems = manager.workspaceList().map { entry in
            let item = command(entry.title, #selector(goToWorkspace))
            item.tag = entry.number
            // A dash marks one that is showing on another monitor.
            item.state = entry.number == workspace ? .on : entry.showing ? .mixed : .off
            return item
        }
        if !workspaceItems.isEmpty { workspaceItems.append(.separator()) }
        let top = menu.index(of: errorItem) + 2         // below the line under the errors
        for (i, item) in workspaceItems.enumerated() { menu.insertItem(item, at: top + i) }
    }

    private func refresh() {
        guard let button = item.button else { return }
        button.title = [workspace.map(String.init), configError == nil ? nil : "⚠︎",
                        sticky.suffix.isEmpty ? nil : sticky.suffix, mode]
            .compactMap { $0 }.map { " \($0)" }.joined()
        let words = [workspace.map { "workspace \($0)" }, configError == nil ? nil : "config error",
                     sticky.spoken, mode.map { "\($0) mode" }]
            .compactMap { $0 }.joined(separator: ", ")
        button.setAccessibilityLabel(words.isEmpty ? "briarWM" : "briarWM, \(words)")
        button.toolTip = configError ?? (words.isEmpty ? nil : words)
    }

    /// A template image, so macOS tints it for light, dark and highlighted menu bars.
    private static let icon: NSImage = {
        let side = BrandMark.gridSize
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            BrandMark.draw(in: ctx, rect: rect)
            return true
        }
        image.isTemplate = true
        return image
    }()

    private func command(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func disabled(_ item: NSMenuItem) -> NSMenuItem {
        item.isEnabled = false
        return item
    }

    @objc private func editConfig() {
        do {
            try ConfigLoader.createIfMissing()
        } catch {
            Log.logger.error("could not create \(ConfigLoader.configURL.path): \(error)")
            return
        }
        open(ConfigLoader.configURL)
    }

    @objc private func showLog() { open(Log.logFileURL) }
    @objc private func goToWorkspace(_ item: NSMenuItem) { manager.switchToDesktop(item.tag) }
    @objc private func reload() { manager.reload() }
    @objc private func toggleLogin() { LoginItem.toggle() }
    @objc private func quit() { NSApp.terminate(nil) }

    /// Many Macs have no app assigned to .yaml, and opening one then does nothing.
    private func open(_ url: URL) {
        if NSWorkspace.shared.open(url) { return }
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        NSWorkspace.shared.open([url], withApplicationAt: textEdit, configuration: NSWorkspace.OpenConfiguration())
    }
}

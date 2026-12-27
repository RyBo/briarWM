import AppKit
import ServiceManagement

/// "Open at Login", kept by macOS itself, so it also shows up in System Settings.
enum LoginItem {
    /// Only an app bundle can be a login item, not a bare binary from `swift build`.
    static var isSupported: Bool { Bundle.main.bundleURL.pathExtension == "app" }
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func toggle() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            Log.logger.error("open at login: \(error)")
        }
        // The user switched it off in System Settings before, and only they can switch it back.
        if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }
}

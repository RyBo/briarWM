import AppKit

/// Start a fresh copy of briarWM and quit this one. Used when Accessibility is granted mid-run
/// (AX clients created before the grant stay broken) and by the `restart` command. The new
/// copy waits for `InstanceLock`, so it doesn't matter that the two overlap for a moment.
enum Relaunch {
    static func now() {
        let bundle = Bundle.main.bundleURL
        if bundle.pathExtension == "app" { relaunchApp(at: bundle) } else { relaunchBinary() }
    }

    /// Go through Launch Services: a copy started as our child process would have its
    /// Accessibility permission looked up through us, and we are about to exit.
    private static func relaunchApp(at url: URL) {
        let options = NSWorkspace.OpenConfiguration()
        options.createsNewApplicationInstance = true
        options.arguments = Array(CommandLine.arguments.dropFirst())
        options.environment = ProcessInfo.processInfo.environment.filter { $0.key.hasPrefix("BRIARWM_") }
        NSWorkspace.shared.openApplication(at: url, configuration: options) { _, error in
            DispatchQueue.main.async {
                if let error { failed(error) } else { NSApp.terminate(nil) }
            }
        }
    }

    private static func relaunchBinary() {
        let proc = Process()
        // arguments[0] is whatever was typed, so "briarWM" found on PATH would resolve
        // against the current directory and fail.
        proc.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        proc.arguments = Array(CommandLine.arguments.dropFirst())
        do {
            try proc.run()
            NSApp.terminate(nil)
        } catch {
            failed(error)
        }
    }

    /// A failed relaunch must not become a silent exit. Stay alive so windows stay managed.
    private static func failed(_ error: Error) {
        Log.logger.error("relaunch failed: \(error)")
    }
}

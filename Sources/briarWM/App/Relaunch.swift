import AppKit

/// Re-exec the current binary with the same arguments and terminate this instance.
/// Used when Accessibility is granted mid-run (AX clients created before the grant
/// stay broken) and by the `restart` command.
enum Relaunch {
    static func now() {
        let proc = Process()
        // arguments[0] is whatever was typed, so "briarWM" found on PATH would resolve
        // against the current directory and fail.
        proc.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        proc.arguments = Array(CommandLine.arguments.dropFirst())
        do {
            try proc.run()
            NSApp.terminate(nil)
        } catch {
            // A failed relaunch must not become a silent exit — stay alive so the running
            // instance keeps managing windows.
            Log.logger.error("relaunch failed: \(error)")
        }
    }
}

import CoreGraphics

/// Every command briarWM can perform, parsed from a config binding value such as
/// `"focus left"`, `"resize right 40"`, `"exec terminal"`, `"mode resize"`.
enum Action: Equatable {
    case focus(Direction)
    case move(Direction)
    case resize(Direction, CGFloat)
    case preselect(Orientation)
    case toggleSplit
    case cycleLayout            // snap the whole desktop to the next preset in the cycle
    case setLayout(LayoutPreset)  // snap the whole desktop to a specific preset
    case balance
    case fullscreen
    case toggleFloat
    case toggleWorkspaceFloat  // float every window on the current desktop; again snaps back
    case focusModeToggle
    case close
    case workspace(Int)        // switch to workspace N (from 1)
    case workspaceNext         // the next one on this monitor (wraps)
    case workspacePrev         // the previous one on this monitor (wraps)
    case workspaceBack         // i3 back_and_forth: the one before the last switch
    case moveToWorkspace(Int)  // send the focused window to workspace N
    case moveWorkspace(Direction)  // move the whole workspace to the next monitor that way
    case gapsAdjust(GapsSide, CGFloat)  // runtime gaps tweak, e.g. "gaps inner +5"
    case gapsReset             // restore the config file's gaps
    case exec(String)        // an `exec` key (e.g. "terminal") or a raw command
    case reload
    case restart
    case enterMode(String)
    case exitMode
    case dumpTree
}

/// Which gap a runtime `gaps` command adjusts.
enum GapsSide: Equatable {
    case inner, outer
}

extension Action {
    static let defaultResizeStep: CGFloat = 40

    /// Parse a binding value. Keyword matching is case-insensitive, but `exec`
    /// arguments preserve their original case (app names are case-sensitive).
    static func parse(_ raw: String) -> Action? {
        let tokens = raw.split(separator: " ").map(String.init)
        guard let head = tokens.first?.lowercased() else { return nil }
        let rest = Array(tokens.dropFirst())
        let lc = rest.map { $0.lowercased() }

        switch head {
        case "focus":
            if lc.first == "mode", lc.dropFirst().first == "toggle" { return .focusModeToggle }
            if let d = lc.first.flatMap(Direction.init(token:)) { return .focus(d) }
            return nil

        case "move":
            if let d = lc.first.flatMap(Direction.init(token:)) { return .move(d) }
            // i3 dialect: "move workspace N", "move to workspace N", "move container to workspace N".
            guard lc.contains("workspace") || lc.contains("desktop") else { return nil }
            if let n = lc.compactMap({ Int($0) }).first { return n > 0 ? .moveToWorkspace(n) : nil }
            // "move workspace to monitor left" (i3 says "output").
            if lc.contains("monitor") || lc.contains("output") {
                return lc.compactMap(Direction.init(token:)).first.map { .moveWorkspace($0) }
            }
            return nil

        case "workspace", "desktop":
            switch lc.first {
            case "next": return .workspaceNext
            case "prev", "previous": return .workspacePrev
            case "back_and_forth", "back": return .workspaceBack
            default:
                guard let n = lc.compactMap({ Int($0) }).first, n > 0 else { return nil }
                return .workspace(n)
            }

        case "resize":
            guard let d = lc.first.flatMap(Direction.init(token:)) else { return nil }
            guard lc.count > 1 else { return .resize(d, defaultResizeStep) }
            // An amount is present but doesn't parse — fail so the validator flags it,
            // rather than silently snapping back to the default step.
            guard let amount = Double(lc[1]) else { return nil }
            return .resize(d, CGFloat(amount))

        case "preselect", "split":
            if lc.first == "toggle" { return .toggleSplit }
            if let o = lc.first.flatMap(Orientation.init(token:)) { return .preselect(o) }
            return nil

        case "toggle":
            switch lc.first {
            case "split": return .toggleSplit
            case "float", "floating": return .toggleFloat
            case "workspace", "desktop":
                // "toggle workspace float" / "toggle desktop floating". Bare "toggle
                // workspace" has no float tail and must not parse.
                let tail = lc.dropFirst().first
                return (tail == "float" || tail == "floating") ? .toggleWorkspaceFloat : nil
            default: return nil
            }

        case "cycle":
            return lc.first == "layout" ? .cycleLayout : nil

        case "layout":
            if lc.first == "cycle" || lc.first == "next" { return .cycleLayout }
            if let p = lc.first.flatMap(LayoutPreset.init(token:)) { return .setLayout(p) }
            return nil

        case "gaps":
            switch lc.first {
            case "reset": return .gapsReset
            case "inner", "outer":
                guard lc.count > 1, let delta = Double(lc[1]) else { return nil }
                return .gapsAdjust(lc.first == "inner" ? .inner : .outer, CGFloat(delta))
            default: return nil
            }

        case "balance": return .balance
        case "fullscreen", "zoom": return .fullscreen
        case "close", "kill": return .close

        case "exec":
            guard !rest.isEmpty else { return nil }
            return .exec(rest.joined(separator: " "))   // original case preserved

        case "reload": return .reload
        case "restart": return .restart

        case "mode":
            guard let name = lc.first else { return nil }
            return name == "default" ? .exitMode : .enterMode(name)

        case "dump":
            return .dumpTree

        default:
            return nil
        }
    }
}

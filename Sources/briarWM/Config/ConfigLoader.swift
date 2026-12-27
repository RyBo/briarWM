import Foundation
import Yams

/// Loads and decodes the YAML config.
enum ConfigLoader {
    static var configURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/briarWM/config.yaml")
    }

    /// The settings and keybindings used when there is no config file: `config.example.yaml`,
    /// compiled into the binary. A bare `Config()` has no keybindings at all, which would tile
    /// a new user's windows and give them no way to control it.
    static func bundledDefaults() -> Config {
        let text = String(decoding: PackageResources.config_example_yaml, as: UTF8.self)
        do {
            return try YAMLDecoder().decode(Config.self, from: text)
        } catch {
            Log.logger.error("bundled default config is invalid: \(error)")
            return Config()
        }
    }

    /// Load the user config. A missing file is a valid state (defaults); a file that
    /// exists but fails to read or parse throws, so callers that already hold a working
    /// config (hot reload) can keep it instead of silently reverting to defaults.
    static func load() throws -> Config {
        let url = configURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            Log.logger.info("no config at \(url.path); using defaults")
            return bundledDefaults()
        }
        let config = try load(from: url)
        for key in try unknownKeys(in: String(contentsOf: url, encoding: .utf8)) {
            Log.logger.warning("config: \(key)")
        }
        // Values that decode fine but would be silently ignored at runtime — warn once here.
        for issue in ConfigValidator.issues(in: config) {
            Log.logger.warning("config: \(issue)")
        }
        return config
    }

    /// Keys that no setting reads. YAML decoding skips these silently, so a typo like
    /// `gap:` or `inner_gap:` otherwise looks like briarWM ignoring the file.
    static func unknownKeys(in yaml: String) throws -> [String] {
        guard let root = try Yams.load(yaml: yaml) as? [String: Any] else { return [] }
        func unknown(_ value: Any?, known: [String], path: String) -> [String] {
            guard let section = value as? [String: Any] else { return [] }
            return section.keys.filter { !known.contains($0) }.sorted().map { "unknown key \"\(path)\($0)\"" }
        }
        return unknown(root, known: Config.CodingKeys.allCases.map(\.rawValue), path: "")
            + unknown(root["gaps"], known: Gaps.CodingKeys.allCases.map(\.rawValue), path: "gaps.")
            + unknown(root["layout"], known: LayoutOptions.CodingKeys.allCases.map(\.rawValue), path: "layout.")
            + unknown(root["focus_indicator"], known: FocusIndicator.CodingKeys.allCases.map(\.rawValue), path: "focus_indicator.")
            + unknown(root["hud"], known: Hud.CodingKeys.allCases.map(\.rawValue), path: "hud.")
            + unknown(root["floating"], known: FloatingRules.CodingKeys.allCases.map(\.rawValue), path: "floating.")
    }

    /// Decode a specific config file, throwing on read/parse failure.
    static func load(from url: URL) throws -> Config {
        let text = try String(contentsOf: url, encoding: .utf8)
        return try YAMLDecoder().decode(Config.self, from: text)
    }
}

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

    /// Write the commented example config where the user's config belongs, unless one is
    /// already there. Someone who installed the app has no checkout to copy it from.
    static func createIfMissing(at url: URL = configURL) throws {
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(PackageResources.config_example_yaml).write(to: url, options: .withoutOverwriting)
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
        func names<K: CodingKey & CaseIterable>(_: K.Type) -> [String] { K.allCases.map(\.stringValue) }

        var out = unknown(root, known: names(Config.CodingKeys.self), path: "")
        out += unknown(root["gaps"], known: names(Gaps.CodingKeys.self), path: "gaps.")
        out += unknown(root["layout"], known: names(LayoutOptions.CodingKeys.self), path: "layout.")
        out += unknown(root["focus_indicator"], known: names(FocusIndicator.CodingKeys.self), path: "focus_indicator.")
        out += unknown(root["hud"], known: names(Hud.CodingKeys.self), path: "hud.")
        out += unknown(root["floating"], known: names(FloatingRules.CodingKeys.self), path: "floating.")
        // A typo inside `match` widens the rule: `title_regx` leaves only the bundle id, so the
        // whole app floats.
        for (index, rule) in (root["rules"] as? [Any] ?? []).enumerated() {
            out += unknown(rule, known: ["match", "floating"], path: "rules[\(index)].")
            let match = (rule as? [String: Any])?["match"]
            out += unknown(match, known: names(Match.CodingKeys.self), path: "rules[\(index)].match.")
        }
        return out
    }

    /// Decode a specific config file, throwing on read/parse failure.
    static func load(from url: URL) throws -> Config {
        let text = try String(contentsOf: url, encoding: .utf8)
        return try YAMLDecoder().decode(Config.self, from: text)
    }
}

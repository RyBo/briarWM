import Foundation
import Testing
@testable import briarWM

@Suite struct ConfigLoaderTests {

    /// Without a config file briarWM must still be controllable from the keyboard.
    @Test func bundledDefaultsAreValidAndHaveBindings() throws {
        let config = ConfigLoader.bundledDefaults()
        #expect(ConfigValidator.issues(in: config).isEmpty)
        #expect(Keymap(config: config).combos(for: Keymap.defaultMode).count > 30)
        #expect(config.modes["resize"] != nil)
    }

    @Test func bundledDefaultsHaveNoUnknownKeys() throws {
        let text = String(decoding: PackageResources.config_example_yaml, as: UTF8.self)
        #expect(try ConfigLoader.unknownKeys(in: text).isEmpty)
    }

    @Test func typosAreReportedWithTheirSection() throws {
        let yaml = """
        gap: { inner: 4 }
        gaps: { inner_gap: 4, outer: 2 }
        layout: { default_ratio: 0.5, autosplit: vertical }
        keybindings: { "alt+h": "focus left" }
        rules: [{ match: { bundle_id: a.b, title_regx: x }, floating: true }]
        """
        #expect(try ConfigLoader.unknownKeys(in: yaml) == [
            "unknown key \"gap\"",
            "unknown key \"gaps.inner_gap\"",
            "unknown key \"layout.autosplit\"",
            "unknown key \"rules[0].match.title_regx\"",
        ])
    }

    @Test func emptyFileHasNoUnknownKeys() throws {
        #expect(try ConfigLoader.unknownKeys(in: "").isEmpty)
    }

    /// "Edit Config…" must give a new user a file to edit and never touch an existing one.
    @Test func createIfMissingWritesTheExampleOnce() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("briarWM/config.yaml")
        try ConfigLoader.createIfMissing(at: url)
        #expect(try ConfigLoader.load(from: url) == ConfigLoader.bundledDefaults())

        try "modifier: cmd".write(to: url, atomically: true, encoding: .utf8)
        try ConfigLoader.createIfMissing(at: url)
        #expect(try ConfigLoader.load(from: url).modifier == "cmd")
    }

    /// Opened from Finder, briarWM starts with a PATH that has no Homebrew in it.
    @Test func execFindsHomebrewToolsWithoutReorderingThePath() {
        let bare = WindowManager.execEnvironment(["PATH": "/usr/bin:/bin", "HOME": "/Users/me", "X": "1"])
        #expect(bare["PATH"] == "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin:/Users/me/.local/bin")
        #expect(bare["X"] == "1")
        let full = WindowManager.execEnvironment(["PATH": "/opt/homebrew/bin:/usr/bin:/usr/local/bin"])
        #expect(full["PATH"] == "/opt/homebrew/bin:/usr/bin:/usr/local/bin")
    }
}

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
}

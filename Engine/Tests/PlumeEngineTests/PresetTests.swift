import Testing
@testable import PlumeEngine

@Suite struct PresetTests {
    @Test func defaultIsScreen() {
        #expect(Preset.default == .screen)
    }

    /// The M0 values, unchanged (design/engine-comparison.md, « Presets »).
    @Test func valuesAreTheDecidedOnes() {
        #expect(Preset.screen.settings == CompressionSettings(maxDPI: 144, jpegQuality: 0.70))
        #expect(Preset.email.settings == CompressionSettings(maxDPI: 96, jpegQuality: 0.55))
        #expect(Preset.highQuality.settings == CompressionSettings(maxDPI: 200, jpegQuality: 0.82))
    }

    @Test func strengthIsMonotonic() {
        // email is the strongest, highQuality the gentlest.
        let email = Preset.email.settings
        let screen = Preset.screen.settings
        let highQuality = Preset.highQuality.settings
        #expect(email.maxDPI < screen.maxDPI)
        #expect(screen.maxDPI < highQuality.maxDPI)
        #expect(email.jpegQuality < screen.jpegQuality)
        #expect(screen.jpegQuality < highQuality.jpegQuality)
    }

    @Test(arguments: Preset.allCases)
    func valuesInRange(preset: Preset) {
        let settings = preset.settings
        #expect(settings.jpegQuality > 0 && settings.jpegQuality <= 1)
        #expect(settings.maxDPI >= 72)
        #expect(settings.minImageSide == 64)
        #expect(settings.downsampleTrigger == 1.1)
    }
}

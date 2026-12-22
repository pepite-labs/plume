import Testing
@testable import PlumeEngine

@Suite struct PresetTests {
    @Test func defaultIsScreen() {
        #expect(Preset.default == .screen)
    }

    @Test func strengthIsMonotonic() {
        // email is the strongest, highQuality the gentlest.
        #expect(Preset.email.maxDPI < Preset.screen.maxDPI)
        #expect(Preset.screen.maxDPI < Preset.highQuality.maxDPI)
        #expect(Preset.email.jpegQuality < Preset.screen.jpegQuality)
        #expect(Preset.screen.jpegQuality < Preset.highQuality.jpegQuality)
    }

    @Test(arguments: Preset.allCases)
    func valuesInRange(preset: Preset) {
        #expect(preset.jpegQuality > 0 && preset.jpegQuality <= 1)
        #expect(preset.maxDPI >= 72)
        #expect(preset.minImageSide == 64)
        #expect(preset.downsampleTrigger == 1.1)
    }
}

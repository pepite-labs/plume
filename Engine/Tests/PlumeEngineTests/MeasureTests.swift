import Foundation
import PlumeMeasure
import Testing

/// The quality metrics of PlumeMeasure on synthetic pages (no PDF needed).
@Suite struct MeasureTests {
    /// A deterministic page: a gradient with a pseudo-random grain, opaque.
    static func page(width: Int, height: Int, seed: UInt32 = 20_261_223) -> RenderedPage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        var state = seed
        for y in 0..<height {
            for x in 0..<width {
                state = state &* 1_664_525 &+ 1_013_904_223
                let grain = Int(state >> 28)
                let base = (y * width + x) * 4
                pixels[base] = UInt8(truncatingIfNeeded: (x * 3 + grain) % 256)
                pixels[base + 1] = UInt8(truncatingIfNeeded: (y * 2 + grain) % 256)
                pixels[base + 2] = UInt8(truncatingIfNeeded: (x + y) % 256)
            }
        }
        return RenderedPage(width: width, height: height, pixels: pixels)
    }

    /// `page` with every R, G and B value moved by up to `amount` (deterministic).
    static func noisy(_ page: RenderedPage, amount: Int) -> RenderedPage {
        var copy = page
        var state: UInt32 = 7
        for index in copy.pixels.indices where index % 4 != 3 {
            state = state &* 1_664_525 &+ 1_013_904_223
            let delta = Int(state >> 24) % (2 * amount + 1) - amount
            copy.pixels[index] = UInt8(clamping: Int(copy.pixels[index]) + delta)
        }
        return copy
    }

    @Test func identicalPagesScoreOne() throws {
        let a = Self.page(width: 64, height: 48)
        let ssim = try #require(PDFInspector.ssim(a, a))
        #expect(abs(ssim - 1) < 1e-12)
        #expect(PDFInspector.psnr(a, a) == .infinity)
    }

    @Test func moreNoiseScoresLower() throws {
        let a = Self.page(width: 64, height: 48)
        let light = try #require(PDFInspector.ssim(a, Self.noisy(a, amount: 4)))
        let strong = try #require(PDFInspector.ssim(a, Self.noisy(a, amount: 40)))
        #expect(light < 1)
        #expect(strong < light)
        #expect(strong > -1)
    }

    @Test func differentSizesOrTooSmallAreRefused() {
        let a = Self.page(width: 64, height: 48)
        #expect(PDFInspector.ssim(a, Self.page(width: 48, height: 64)) == nil)
        let tiny = Self.page(width: 4, height: 4)
        #expect(PDFInspector.ssim(tiny, tiny) == nil)
    }
}

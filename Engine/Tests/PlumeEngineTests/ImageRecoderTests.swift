import Foundation
import Testing
@testable import PlumeEngine

/// The image path without the corpus: synthetic samples in, JPEG out.
@Suite struct ImageRecoderTests {
    /// Deterministic « noisy » samples (a gradient plus a pseudo-random pattern).
    static func samples(width: Int, height: Int, components: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: width * height * components)
        var state: UInt32 = 20_261_223
        for y in 0..<height {
            for x in 0..<width {
                for c in 0..<components {
                    state = state &* 1_664_525 &+ 1_013_904_223
                    let noise = Int(state >> 27)
                    bytes[(y * width + x) * components + c] = UInt8(truncatingIfNeeded: (x + y + c * 40) / 3 + noise)
                }
            }
        }
        return Data(bytes)
    }

    static func isJPEG(_ data: Data) -> Bool {
        data.count > 4 && data[data.startIndex] == 0xFF && data[data.startIndex + 1] == 0xD8
    }

    @Test func downsampledSizeKeepsTheAspectRatio() {
        func size(_ width: Int, _ height: Int, _ target: Int) -> [Int] {
            let result = ImageRecoder.downsampledSize(width: width, height: height, targetLongSide: target)
            return [result.width, result.height]
        }
        #expect(size(4032, 3024, 1684) == [1684, 1263])
        #expect(size(3024, 4032, 1684) == [1263, 1684])
        #expect(size(500, 400, 1684) == [500, 400])
        #expect(size(10_000, 1, 100) == [100, 1])
    }

    @Test(arguments: [1, 3])
    func rawSamplesAreDownsampledAndEncoded(components: Int) throws {
        let data = Self.samples(width: 300, height: 200, components: components)
        let result = try #require(ImageRecoder.recodeRaw(data, width: 300, height: 200, components: components,
                                                         targetLongSide: 150, quality: 0.7))
        #expect(result.width == 150)
        #expect(result.height == 100)
        #expect(Self.isJPEG(result.data))
        #expect(result.data.count < data.count)
    }

    @Test func rawSamplesAtTheSameSize() throws {
        let data = Self.samples(width: 128, height: 96, components: 3)
        let result = try #require(ImageRecoder.recodeRaw(data, width: 128, height: 96, components: 3,
                                                         targetLongSide: nil, quality: 0.7))
        #expect(result.width == 128 && result.height == 96)
    }

    @Test func shortSampleDataIsRefused() {
        let data = Self.samples(width: 100, height: 10, components: 3)
        #expect(ImageRecoder.recodeRaw(data, width: 100, height: 100, components: 3, targetLongSide: nil,
                                       quality: 0.7) == nil)
        #expect(ImageRecoder.recodeRaw(data, width: 10, height: 10, components: 4, targetLongSide: nil,
                                       quality: 0.7) == nil)
    }

    /// A JPEG in, a smaller JPEG out, with the same number of components.
    @Test(arguments: [1, 3])
    func jpegIsDownsampled(components: Int) throws {
        let data = Self.samples(width: 800, height: 600, components: components)
        let original = try #require(ImageRecoder.recodeRaw(data, width: 800, height: 600, components: components,
                                                           targetLongSide: nil, quality: 0.9))
        let result = try #require(ImageRecoder.recodeJPEG(original.data, targetLongSide: 200, components: components,
                                                          quality: 0.7))
        #expect(max(result.width, result.height) == 200)
        #expect(Self.isJPEG(result.data))
        #expect(result.data.count < original.data.count)
    }

    @Test func notAJPEGIsRefused() {
        #expect(ImageRecoder.recodeJPEG(Data("not a jpeg".utf8), targetLongSide: 100, components: 3,
                                        quality: 0.7) == nil)
    }
}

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

    /// Soft-mask resampling: rows without padding, the right size, a uniform mask stays uniform.
    @Test func grayIsResized() throws {
        let uniform = Data(repeating: 200, count: 301 * 203)
        let resized = try #require(ImageRecoder.resizeGray(uniform, width: 301, height: 203, newWidth: 101,
                                                           newHeight: 67))
        #expect(resized.count == 101 * 67)
        // Inside a 3-pixel border (the filter's edge handling is Core Graphics' business).
        let bytes = [UInt8](resized)
        let interior = (3..<64).flatMap { row in (3..<98).map { bytes[row * 101 + $0] } }
        #expect(interior.allSatisfy { abs(Int($0) - 200) <= 1 })
        let samples = Self.samples(width: 301, height: 203, components: 1)
        #expect(ImageRecoder.resizeGray(samples, width: 301, height: 203, newWidth: 150, newHeight: 101)?.count
            == 150 * 101)
        #expect(ImageRecoder.resizeGray(samples, width: 400, height: 400, newWidth: 10, newHeight: 10) == nil)
    }

    /// Row 0 of the samples is the top of the image, before and after resampling (PDF image samples start at the
    /// top-left corner).
    @Test func grayResizeKeepsTheOrientation() throws {
        let width = 120
        let height = 80
        let samples = Data((0..<(width * height)).map { $0 / width < height / 2 ? UInt8(0) : UInt8(255) })
        let resized = try #require(ImageRecoder.resizeGray(samples, width: width, height: height, newWidth: 60,
                                                           newHeight: 40))
        let bytes = [UInt8](resized)
        let firstRow = bytes[0..<60]
        let lastRow = bytes[(39 * 60)..<(40 * 60)]
        #expect(firstRow.allSatisfy { $0 <= 8 }, "row 0: \(Array(firstRow))")
        #expect(lastRow.allSatisfy { $0 >= 247 }, "last row: \(Array(lastRow))")
    }

    @Test func notAJPEGIsRefused() {
        #expect(ImageRecoder.recodeJPEG(Data("not a jpeg".utf8), targetLongSide: 100, components: 3,
                                        quality: 0.7) == nil)
    }
}

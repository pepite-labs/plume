import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import PlumeEngine

/// `JPEGMarkers.strippingICC` on hand-built marker sequences, and on ImageIO's own output.
@Suite struct JPEGMarkersTests {
    /// A segment: 0xFF, the marker code, the big-endian length (payload + 2), the payload.
    static func segment(_ code: UInt8, _ payload: [UInt8]) -> [UInt8] {
        let length = payload.count + 2
        return [0xFF, code, UInt8(length >> 8), UInt8(length & 0xFF)] + payload
    }

    static let soi: [UInt8] = [0xFF, 0xD8]
    static let app0 = segment(0xE0, Array("JFIF".utf8) + [0, 1, 2, 0, 0, 1, 0, 1, 0, 0])
    static let icc1 = segment(0xE2, Array("ICC_PROFILE".utf8) + [0, 1, 2] + [UInt8](repeating: 0xAB, count: 40))
    static let icc2 = segment(0xE2, Array("ICC_PROFILE".utf8) + [0, 2, 2] + [UInt8](repeating: 0xCD, count: 20))
    static let mpf = segment(0xE2, Array("MPF".utf8) + [0, 9, 9])
    static let app14 = segment(0xEE, Array("Adobe".utf8) + [0, 100, 0, 0, 0, 0, 1])
    static let dqt = segment(0xDB, [0] + [UInt8](repeating: 1, count: 64))
    /// SOS, then scan bytes that contain a stuffed 0xFF 0x00 and look like nothing to the header parser, then EOI.
    static let scan = segment(0xDA, [1, 1, 0, 0, 63, 0]) + [0x12, 0xFF, 0x00, 0xE2, 0x34, 0xFF, 0xD9]

    static func data(_ parts: [UInt8]...) -> Data { Data(parts.joined()) }

    @Test func iccSegmentsAreRemovedAndTheRestKept() {
        let input = Self.data(Self.soi, Self.app0, Self.icc1, Self.icc2, Self.app14, Self.mpf, Self.dqt, Self.scan)
        let expected = Self.data(Self.soi, Self.app0, Self.app14, Self.mpf, Self.dqt, Self.scan)
        #expect(JPEGMarkers.strippingICC(input) == expected)
    }

    @Test func app14IsKeptByteForByte() {
        let output = JPEGMarkers.strippingICC(Self.data(Self.soi, Self.icc1, Self.app14, Self.dqt, Self.scan))
        #expect(output.range(of: Data(Self.app14)) != nil)
        #expect(output.range(of: Data("ICC_PROFILE".utf8)) == nil)
    }

    @Test func withoutICCTheInputIsReturnedAsItIs() {
        let input = Self.data(Self.soi, Self.app0, Self.dqt, Self.scan)
        #expect(JPEGMarkers.strippingICC(input) == input)
    }

    @Test func fillBytesBeforeAMarkerAreAccepted() {
        let input = Self.data(Self.soi, [0xFF], Self.icc1, Self.app0, Self.scan)
        #expect(JPEGMarkers.strippingICC(input) == Self.data(Self.soi, Self.app0, Self.scan))
    }

    @Test func malformedInputIsReturnedUnchanged() {
        let truncated = Self.data(Self.soi, Self.icc1.dropLast(10).map { $0 })
        #expect(JPEGMarkers.strippingICC(truncated) == truncated)
        let noSOI = Self.data(Self.app0, Self.icc1, Self.scan)
        #expect(JPEGMarkers.strippingICC(noSOI) == noSOI)
        let noSOS = Self.data(Self.soi, Self.icc1, Self.app0)
        #expect(JPEGMarkers.strippingICC(noSOS) == noSOS)
        let garbage = Self.data(Self.soi, Self.icc1, [0x00, 0x11], Self.scan)
        #expect(JPEGMarkers.strippingICC(garbage) == garbage)
        #expect(JPEGMarkers.strippingICC(Data()) == Data())
    }

    /// ImageIO's own output: when it embeds an ICC profile, `strippingICC` removes it; the JPEGs Plume writes carry
    /// none and still decode. Whether ImageIO embeds one is printed, not asserted (it depends on the macOS version).
    @Test(arguments: [1, 3])
    func imageIOOutputLosesItsProfile(components: Int) throws {
        let width = 120
        let height = 80
        let samples = ImageRecoderTests.samples(width: width, height: height, components: components)
        let provider = try #require(CGDataProvider(data: samples as CFData))
        let image = try #require(CGImage(width: width, height: height, bitsPerComponent: 8,
                                         bitsPerPixel: 8 * components, bytesPerRow: width * components,
                                         space: ImageRecoder.colorSpace(components: components),
                                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                         provider: provider, decode: nil, shouldInterpolate: false,
                                         intent: .defaultIntent))
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output as CFMutableData,
                                                                        UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image,
                                   [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        let raw = Data(referencing: output)
        let hadProfile = raw.range(of: JPEGMarkers.iccIdentifier) != nil
        print("JPEGMarkersTests: ImageIO embedded an ICC profile (\(components) component(s)): \(hadProfile)")
        let stripped = JPEGMarkers.strippingICC(raw)
        #expect(stripped.range(of: JPEGMarkers.iccIdentifier) == nil)
        if hadProfile {
            #expect(stripped.count < raw.count)
        } else {
            #expect(stripped == raw)
        }

        let result = try #require(ImageRecoder.recodeRaw(samples, width: width, height: height,
                                                         components: components, targetLongSide: nil, quality: 0.7))
        #expect(result.data.range(of: JPEGMarkers.iccIdentifier) == nil)
        #expect(ImageRecoderTests.isJPEG(result.data))
        let decoded = try #require(ImageRecoder.recodeJPEG(result.data, targetLongSide: 60, components: components,
                                                           quality: 0.7))
        #expect(max(decoded.width, decoded.height) == 60)
    }
}

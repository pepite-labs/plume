/// Why an image was left untouched. Raw values are the names used by the test corpus manifest
/// (`tools/corpus/make_corpus.py`, `SKIP_REASONS`) and by the benchmark reports.
public enum SkipReason: String, CaseIterable, Codable, Hashable, Sendable {
    /// A stencil mask (`/ImageMask true`): 1 bit, no colour space.
    case imageMask
    /// A filter Plume does not decode: JBIG2, CCITT fax, JPEG 2000, or another single filter.
    case jbig2
    case ccitt
    case jpx
    case unsupportedFilter
    /// More than one filter in the `/Filter` array.
    case filterChain
    /// Colour spaces that are left alone.
    case indexed
    case cmyk
    case separation
    case deviceN
    case lab
    case otherColorSpace
    /// Bit depths other than 8 (1-bit images are already efficient; 16-bit ones are rare and kept).
    case bitsPerComponent1
    case lowBitDepth
    case bitsPerComponent16
    /// A `/Decode` array (re-encoding would have to apply it).
    case decode
    /// A colour-key `/Mask` array (JPEG noise would break the keying).
    case colorKeyMask
    /// Smaller than `Preset.minImageSide` on its longest side.
    case small
    /// Missing or invalid `/Width`, `/Height` or `/BitsPerComponent`.
    case invalid
}

/// What an engine did to one file.
public struct CompressionReport: Equatable, Sendable {
    public var imagesRecoded: Int
    public var imagesSkipped: [SkipReason: Int]
    public var warnings: [String]

    public init(imagesRecoded: Int = 0, imagesSkipped: [SkipReason: Int] = [:], warnings: [String] = []) {
        self.imagesRecoded = imagesRecoded
        self.imagesSkipped = imagesSkipped
        self.warnings = warnings
    }
}

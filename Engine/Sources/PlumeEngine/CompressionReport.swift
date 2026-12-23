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
    /// Smaller than `CompressionSettings.minImageSide` on its longest side.
    case small
    /// Missing or invalid `/Width`, `/Height` or `/BitsPerComponent`.
    case invalid

    // Reasons decided by the engine after the eligibility rules (not in the corpus manifest's SKIP_REASONS).

    /// A JPEG image already at or below the preset's resolution: never re-encoded without downsampling, to avoid
    /// generation loss.
    case resolutionOK
    /// The re-encoded image was not at least 10 % smaller than the original stream: the original is kept.
    case notSmaller
    /// The image's `/SMask` has a `/Matte` entry, which requires the mask and the image to keep the same size
    /// (ISO 32000-1, 11.6.5.3).
    case smaskMatte
    /// The image data could not be read or decoded (damaged stream, unexpected length): left as it is.
    case decodeFailed
}

/// What an engine did to one file.
public struct CompressionReport: Equatable, Sendable {
    public var imagesRecoded: Int
    public var imagesSkipped: [SkipReason: Int]
    /// Soft masks (`/SMask`) downsampled to the size of their re-encoded image (each mask once, even when shared).
    /// Masks are not counted in `imagesRecoded` or `imagesSkipped`, which together count the images reached from the
    /// pages.
    public var softMasksDownsampled: Int
    /// Soft masks left at their size although their image was downsampled: outside the one case Plume resamples
    /// (8-bit DeviceGray, Flate or unfiltered, no /Decode other than [0 1], no /Matte), not smaller once resampled, or
    /// unreadable. Legal (ISO 32000-1, 11.6.5.3); they only weigh more than needed. Each mask once.
    public var softMasksKept: Int
    /// True when qpdf reported warnings while reading the original (a damaged cross-reference table, objects at the
    /// wrong offsets, …): the file was repaired on the way, and the output is the repaired file. The app shows it as
    /// a note, not as an error.
    public var repaired: Bool
    public var warnings: [String]

    public init(imagesRecoded: Int = 0, imagesSkipped: [SkipReason: Int] = [:], softMasksDownsampled: Int = 0,
                softMasksKept: Int = 0, repaired: Bool = false, warnings: [String] = []) {
        self.imagesRecoded = imagesRecoded
        self.imagesSkipped = imagesSkipped
        self.softMasksDownsampled = softMasksDownsampled
        self.softMasksKept = softMasksKept
        self.repaired = repaired
        self.warnings = warnings
    }
}

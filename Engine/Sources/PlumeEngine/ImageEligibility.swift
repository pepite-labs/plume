/// The colour space of an image XObject, as far as eligibility is concerned.
public enum ImageColorSpace: Equatable, Sendable {
    case deviceGray
    case deviceRGB
    /// `/ICCBased` with its `/N` (number of components).
    case iccBased(components: Int)
    case deviceCMYK
    case indexed
    case separation
    case deviceN
    case lab
    /// Any other colour space (CalRGB, CalGray, Pattern, …).
    case other(String)
    /// No `/ColorSpace` entry (normal for an image mask; otherwise invalid).
    case missing
}

/// The colour-key or soft mask of an image (`/Mask`).
public enum ImageMaskEntry: Equatable, Sendable {
    case none
    /// `/Mask` is a stream (an explicit mask): left as it is, the image can still be re-encoded.
    case stream
    /// `/Mask` is an array of colour ranges (colour-key masking).
    case colorKeyArray
}

/// The facts read from an image XObject's dictionary that decide whether Plume may re-encode it.
public struct ImageProperties: Equatable, Sendable {
    public var width: Int
    public var height: Int
    /// `/BitsPerComponent`; nil when absent (normal for an image mask).
    public var bitsPerComponent: Int?
    /// `/ImageMask true`.
    public var isImageMask: Bool
    public var colorSpace: ImageColorSpace
    /// `/Filter` names without the slash, in order (empty when the stream is not filtered).
    public var filters: [String]
    /// A `/Decode` array is present.
    public var hasDecode: Bool
    public var mask: ImageMaskEntry

    public init(width: Int, height: Int, bitsPerComponent: Int?, isImageMask: Bool = false,
                colorSpace: ImageColorSpace, filters: [String], hasDecode: Bool = false,
                mask: ImageMaskEntry = .none) {
        self.width = width
        self.height = height
        self.bitsPerComponent = bitsPerComponent
        self.isImageMask = isImageMask
        self.colorSpace = colorSpace
        self.filters = filters
        self.hasDecode = hasDecode
        self.mask = mask
    }
}

/// Whether an image may be re-encoded, or why it is left alone (product decision P5: images that are already
/// efficient, and those Plume cannot safely decode, are kept as they are).
public enum ImageDecision: Equatable, Sendable {
    case eligible
    case skip(SkipReason)
}

public enum ImageEligibility {
    /// Filters whose output Plume can decode (or pass straight to ImageIO, for DCT).
    public static let decodableFilters: Set<String> = ["DCTDecode", "FlateDecode", "LZWDecode"]

    /// Classifies one image. The order of the tests matters: `/ImageMask` comes first, because a stencil mask also has
    /// one bit per component and no colour space, and must be reported as `imageMask`, not `bitsPerComponent1`.
    public static func classify(_ image: ImageProperties, settings: CompressionSettings) -> ImageDecision {
        if image.isImageMask {
            return .skip(.imageMask)
        }
        if image.filters.contains("JBIG2Decode") { return .skip(.jbig2) }
        if image.filters.contains("CCITTFaxDecode") { return .skip(.ccitt) }
        if image.filters.contains("JPXDecode") { return .skip(.jpx) }
        if image.filters.count > 1 { return .skip(.filterChain) }
        if let filter = image.filters.first, !decodableFilters.contains(filter) {
            return .skip(.unsupportedFilter)
        }
        switch image.colorSpace {
        case .deviceGray, .deviceRGB, .iccBased(components: 1), .iccBased(components: 3):
            break
        case .iccBased(components: 4), .deviceCMYK:
            return .skip(.cmyk)
        case .indexed:
            return .skip(.indexed)
        case .separation:
            return .skip(.separation)
        case .deviceN:
            return .skip(.deviceN)
        case .lab:
            return .skip(.lab)
        case .missing:
            return .skip(.invalid)
        case .iccBased, .other:
            return .skip(.otherColorSpace)
        }
        guard let bits = image.bitsPerComponent, image.width > 0, image.height > 0 else {
            return .skip(.invalid)
        }
        switch bits {
        case 8: break
        case 1: return .skip(.bitsPerComponent1)
        case 2, 4: return .skip(.lowBitDepth)
        case 16: return .skip(.bitsPerComponent16)
        default: return .skip(.invalid)
        }
        if image.hasDecode {
            return .skip(.decode)
        }
        if image.mask == .colorKeyArray {
            return .skip(.colorKeyMask)
        }
        if max(image.width, image.height) < settings.minImageSide {
            return .skip(.small)
        }
        return .eligible
    }
}

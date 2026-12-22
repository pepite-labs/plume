/// The quality presets (product decision P6). The values are provisional: they are tuned on the test corpus.
public enum Preset: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    /// For reading on screen: the default.
    case screen
    /// Stronger, for sending by e-mail.
    case email
    /// Gentler, when quality matters more than size.
    case highQuality

    public static let `default`: Preset = .screen

    public var id: String { rawValue }

    /// Images are downsampled to at most this resolution, measured against the page they are drawn on.
    public var maxDPI: Double {
        switch self {
        case .screen: 144
        case .email: 96
        case .highQuality: 200
        }
    }

    /// JPEG quality for re-encoded images, from 0 (smallest) to 1 (best).
    public var jpegQuality: Double {
        switch self {
        case .screen: 0.70
        case .email: 0.55
        case .highQuality: 0.82
        }
    }

    /// Images whose longest side is below this many pixels are left alone.
    public var minImageSide: Int { 64 }

    /// Only downsample when the image is more than this factor above the target size (10 %).
    public var downsampleTrigger: Double { 1.1 }
}

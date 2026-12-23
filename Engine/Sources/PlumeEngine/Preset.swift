/// The values that drive one compression: what every engine receives. A preset is a named set of them
/// (`Preset.settings`).
public struct CompressionSettings: Codable, Hashable, Sendable {
    /// Images are downsampled to at most this resolution, measured against the page they are drawn on.
    public var maxDPI: Double
    /// JPEG quality for re-encoded images, from 0 (smallest) to 1 (best).
    public var jpegQuality: Double
    /// Images whose longest side is below this many pixels are left alone.
    public var minImageSide: Int
    /// Only downsample when the image is more than this factor above the target size (1.1 = 10 %).
    public var downsampleTrigger: Double

    public init(maxDPI: Double, jpegQuality: Double, minImageSide: Int = 64, downsampleTrigger: Double = 1.1) {
        self.maxDPI = maxDPI
        self.jpegQuality = jpegQuality
        self.minImageSide = minImageSide
        self.downsampleTrigger = downsampleTrigger
    }
}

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

    /// The preset's values (design/engine-comparison.md, « Presets »).
    public var settings: CompressionSettings {
        switch self {
        case .screen: CompressionSettings(maxDPI: 144, jpegQuality: 0.70)
        case .email: CompressionSettings(maxDPI: 96, jpegQuality: 0.55)
        case .highQuality: CompressionSettings(maxDPI: 200, jpegQuality: 0.82)
        }
    }
}

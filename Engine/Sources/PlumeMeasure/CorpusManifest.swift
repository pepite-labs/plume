import Foundation

/// `manifest.json` of the generated test corpus (tools/corpus/make_corpus.py): the single source of truth for the
/// corpus tests and the benchmark. Only the fields they use are decoded; unknown fields are ignored.
public struct CorpusManifest: Decodable, Sendable {
    public struct File: Decodable, Sendable {
        public var kind: String
        public var pages: Int
        public var hasText: Bool
        public var images: Int
        /// The expected outcome per preset raw value: "compressed", "alreadyOptimised", "passwordRequired",
        /// "restricted", "signed", "unreadable", "any".
        public var expected: [String: String]
        public var bytes: Int
        /// Provisional upper bound of bytes out / bytes in with the qpdf+ImageIO engine and the Screen preset.
        public var screenMaxRatio: Double?
        /// edge-cases.pdf: the number of images per skip reason (names of `SkipReason`).
        public var skipCounts: [String: Int]?
        /// edge-cases.pdf: images that pass the eligibility rules.
        public var eligibleImages: Int?
        /// The generated images' pixel size [width, height], for the files made of same-sized images.
        public var imagePx: [Int]?
        /// smask-photo.pdf: images with a soft mask, distinct masks, and masks in the safe case Plume downsamples.
        public var smaskImages: Int?
        public var smaskMasks: Int?
        public var smaskResamplable: Int?
        /// damaged-xref.pdf: true when qpdf must repair the file while reading it (`CompressionReport.repaired`).
        public var repaired: Bool?

        enum CodingKeys: String, CodingKey {
            case kind, pages, images, expected, bytes
            case hasText = "has_text"
            case screenMaxRatio = "screen_max_ratio"
            case skipCounts = "skip_counts"
            case eligibleImages = "eligible_images"
            case imagePx = "image_px"
            case smaskImages = "smask_images"
            case smaskMasks = "smask_masks"
            case smaskResamplable = "smask_resamplable"
            case repaired
        }
    }

    /// True for a corpus generated with --small (ratio thresholds do not apply).
    public var small: Bool
    public var presets: [String]
    public var skipReasons: [String]
    public var files: [String: File]

    enum CodingKeys: String, CodingKey {
        case small, presets, files
        case skipReasons = "skip_reasons"
    }

    public static func load(from folder: URL) throws -> CorpusManifest {
        let data = try Data(contentsOf: folder.appendingPathComponent("manifest.json", isDirectory: false))
        return try JSONDecoder().decode(CorpusManifest.self, from: data)
    }

    /// File names in a stable order.
    public var fileNames: [String] { files.keys.sorted() }
}

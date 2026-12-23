import CQPDF
import Foundation

/// The qpdf + ImageIO engine (product decision P4): image XObjects reached from the pages are downsampled to the
/// preset's resolution and re-encoded as JPEG; text, vectors, links and forms are not touched; then qpdf's lossless
/// clean-up (object streams, Flate recompression, deterministic /ID) writes the file.
///
/// Resolution is measured against the page: an image is assumed never to be drawn larger than the page that uses it
/// (CropBox, else MediaBox, inherited and scaled by /UserUnit), and an image shared by several pages takes the
/// largest. This is safe (an image placed small is downsampled less than it could be). Inline images, annotation
/// appearances, patterns and Type 3 glyphs are left alone in M0.
///
/// Per image: the eligibility rules (`ImageEligibility`); a JPEG is only re-encoded when it is downsampled (no
/// generation loss for nothing); Flate, LZW or unfiltered images are re-encoded even at the same size; the new
/// stream is kept only when it is under `keepRatio` of the old one. An image whose /SMask has /Matte is skipped, as
/// the mask would have to be resized with it; other soft masks and explicit /Mask streams are left as they are,
/// which ISO 32000-1 allows (8.9.6.3 and 11.6.5.3: the mask is mapped to the same unit square as the image, its
/// size may differ, except with /Matte). Encrypted and signed files are refused (P5).
public struct QPDFImageEngine: PdfCompressionEngine {
    public let id = "qpdf-imageio"

    /// A re-encoded image replaces the original only when it is smaller than this fraction of the old stream.
    static let keepRatio = 0.9
    /// Images with more samples than this (width × height × components) are left alone, to bound memory.
    static let maxSamples = 250_000_000
    /// Form XObjects nested deeper than this are not walked (the visited set already stops cycles).
    static let maxFormDepth = 32

    public init() {}

    /// The version of the linked qpdf library, for reports and the About box.
    public static var qpdfVersion: String { QPDFDocument.libraryVersion }

    @concurrent
    public func compress(input: URL, output: URL, preset: Preset) async throws -> CompressionReport {
        try PDFPreflight.check(input)
        try Task.checkCancellation()
        let document = try QPDFDocument(job: QPDFDocument.cleanupJob(input: input, output: output))
        var report = CompressionReport()

        let images = try Self.collectImages(document)
        document.releaseHandles()
        // A stable order, so that runs are reproducible.
        let ordered = images.sorted {
            ($0.key.number, $0.key.generation) < ($1.key.number, $1.key.generation)
        }
        for (id, maxSide) in ordered {
            try Task.checkCancellation()
            let outcome = try Self.process(id, maxSidePoints: maxSide, document: document, preset: preset,
                                           warnings: &report.warnings)
            switch outcome {
            case .recoded:
                report.imagesRecoded += 1
            case .skipped(let reason):
                report.imagesSkipped[reason, default: 0] += 1
            }
            document.releaseHandles()
        }

        try Task.checkCancellation()
        let hadWarnings: Bool
        do {
            hadWarnings = try document.write()
        } catch {
            // Never leave a partial output behind.
            try? FileManager.default.removeItem(at: output)
            throw error
        }
        report.warnings += document.takeWarnings()
        if hadWarnings && report.warnings.isEmpty {
            report.warnings.append("qpdf reported warnings while writing the file")
        }
        return report
    }

    enum ImageOutcome: Equatable {
        case recoded
        case skipped(SkipReason)
    }

    // MARK: Walking the pages

    /// Every image XObject reached from a page's resources (inherited ones included) and from the Form XObjects
    /// they name, recursively, with the largest page side (in points) over the pages that use it.
    static func collectImages(_ document: QPDFDocument) throws -> [ObjectID: Double] {
        guard let pageCount = document.pageCount else {
            throw PlumeError.unreadable("the page tree could not be read")
        }
        var images: [ObjectID: Double] = [:]
        for index in 0..<pageCount {
            let page = document.page(index)
            let side = pageMaxSide(page, document: document)
            // One visited set per page: it stops Form cycles; a Form used on several pages is walked for each, so
            // its images get the largest page side.
            var visitedForms = Set<ObjectID>()
            if let resources = document.inherited(page, "/Resources") {
                walk(resources, maxSidePoints: side, document: document, images: &images,
                     visitedForms: &visitedForms, depth: 0)
            }
            document.releaseHandles()
        }
        return images
    }

    /// The longest side of the page's CropBox (else MediaBox), in points, times /UserUnit; A4's 842 pt when neither
    /// box can be read.
    static func pageMaxSide(_ page: qpdf_oh, document: QPDFDocument) -> Double {
        let unit = document.number(document.value(page, "/UserUnit")).flatMap { $0 > 0 ? $0 : nil } ?? 1
        for key in ["/CropBox", "/MediaBox"] {
            let numbers = document.arrayItems(document.inherited(page, key)).compactMap { document.number($0) }
            guard numbers.count == 4 else { continue }
            let side = max(abs(numbers[2] - numbers[0]), abs(numbers[3] - numbers[1]))
            if side > 0 { return side * unit }
        }
        return 842
    }

    static func walk(_ resources: qpdf_oh, maxSidePoints: Double, document: QPDFDocument,
                     images: inout [ObjectID: Double], visitedForms: inout Set<ObjectID>, depth: Int) {
        guard depth < maxFormDepth, let xobjects = document.value(resources, "/XObject"),
              document.isDictionary(xobjects) else { return }
        for key in document.keys(xobjects) {
            guard let xobject = document.value(xobjects, key), document.isStream(xobject) else { continue }
            let id = document.objectID(xobject)
            guard id.number != 0 else { continue }
            switch document.name(document.value(xobject, "/Subtype")) {
            case "/Image":
                images[id] = max(images[id] ?? 0, maxSidePoints)
            case "/Form":
                // A Form without /Resources uses its page's, already walked.
                guard visitedForms.insert(id).inserted,
                      let formResources = document.value(xobject, "/Resources") else { continue }
                walk(formResources, maxSidePoints: maxSidePoints, document: document, images: &images,
                     visitedForms: &visitedForms, depth: depth + 1)
            default:
                continue
            }
        }
    }

    // MARK: One image

    /// Re-encodes one image when the rules allow it. Reading and decoding failures leave the image as it is
    /// (`decodeFailed`, with a warning); a failure while the stream is being replaced is thrown, because the image
    /// could then be half-updated.
    static func process(_ id: ObjectID, maxSidePoints: Double, document: QPDFDocument, preset: Preset,
                        warnings: inout [String]) throws -> ImageOutcome {
        let stream = document.object(id: id.number, generation: id.generation)
        let prepared: Prepared
        do {
            switch try prepare(stream, maxSidePoints: maxSidePoints, document: document, preset: preset) {
            case .skip(let reason):
                return .skipped(reason)
            case .replace(let result, let oldLength):
                guard Double(result.data.count) < Double(oldLength) * keepRatio else { return .skipped(.notSmaller) }
                prepared = .replace(result, oldLength: oldLength)
            }
        } catch {
            if warnings.count < 20 {
                warnings.append("image \(id.number) \(id.generation) left as it is: \(error)")
            }
            return .skipped(.decodeFailed)
        }
        guard case .replace(let result, _) = prepared else { return .skipped(.invalid) }
        try document.replaceWithJPEG(stream, data: result.data)
        try document.setInt(stream, "/Width", result.width)
        try document.setInt(stream, "/Height", result.height)
        try document.setInt(stream, "/BitsPerComponent", 8)
        // /ColorSpace is kept (an ICCBased reference included): the JPEG has the same number of components.
        return .recoded
    }

    enum Prepared {
        case skip(SkipReason)
        case replace(ImageRecoder.Result, oldLength: Int)
    }

    static func prepare(_ stream: qpdf_oh, maxSidePoints: Double, document: QPDFDocument,
                        preset: Preset) throws -> Prepared {
        guard document.isStream(stream) else { return .skip(.invalid) }
        let properties = imageProperties(stream, document: document)
        if case .skip(let reason) = ImageEligibility.classify(properties, preset: preset) {
            return .skip(reason)
        }
        if let softMask = document.value(stream, "/SMask"), document.hasKey(softMask, "/Matte") {
            return .skip(.smaskMatte)
        }
        let isGray = properties.colorSpace == .deviceGray || properties.colorSpace == .iccBased(components: 1)
        let components = isGray ? 1 : 3
        let width = properties.width
        let height = properties.height
        guard Double(width) * Double(height) * Double(components) <= Double(maxSamples) else {
            return .skip(.invalid)
        }

        let target = max(1, Int((maxSidePoints / 72 * preset.maxDPI).rounded(.up)))
        let downsample = Double(max(width, height)) > Double(target) * preset.downsampleTrigger
        let isJPEG = properties.filters == ["DCTDecode"]
        if isJPEG {
            guard downsample else { return .skip(.resolutionOK) }
            // /DecodeParms on a JPEG (/ColorTransform) changes how it must be decoded: not handled in M0.
            if document.hasKey(stream, "/DecodeParms") { return .skip(.unsupportedFilter) }
        }

        let raw = try document.streamData(stream, level: qpdf_dl_none).data
        let recoded: ImageRecoder.Result?
        if isJPEG {
            recoded = ImageRecoder.recodeJPEG(raw, targetLongSide: target, components: components,
                                              quality: preset.jpegQuality)
        } else {
            let decoded = try document.streamData(stream, level: qpdf_dl_specialized)
            guard decoded.filtered || properties.filters.isEmpty else { return .skip(.decodeFailed) }
            recoded = ImageRecoder.recodeRaw(decoded.data, width: width, height: height, components: components,
                                             targetLongSide: downsample ? target : nil, quality: preset.jpegQuality)
        }
        guard let result = recoded else { return .skip(.decodeFailed) }
        return .replace(result, oldLength: raw.count)
    }

    /// The facts of an image XObject's dictionary that `ImageEligibility` needs.
    static func imageProperties(_ stream: qpdf_oh, document: QPDFDocument) -> ImageProperties {
        let filterValue = document.value(stream, "/Filter")
        var filters: [String] = []
        if let single = document.name(filterValue) {
            filters = [String(single.dropFirst())]
        } else if let filterValue, document.isArray(filterValue) {
            filters = document.arrayItems(filterValue).map { document.name($0).map { String($0.dropFirst()) } ?? "?" }
        }
        let mask: ImageMaskEntry
        if let value = document.value(stream, "/Mask") {
            // Anything but a stream is treated as a colour-key array (skipped): JPEG noise would break the keying.
            mask = document.isStream(value) ? .stream : .colorKeyArray
        } else {
            mask = .none
        }
        return ImageProperties(
            width: document.int(document.value(stream, "/Width")) ?? 0,
            height: document.int(document.value(stream, "/Height")) ?? 0,
            bitsPerComponent: document.int(document.value(stream, "/BitsPerComponent")),
            isImageMask: document.bool(document.value(stream, "/ImageMask")) ?? false,
            colorSpace: colorSpace(document.value(stream, "/ColorSpace"), document: document),
            filters: filters,
            hasDecode: document.hasKey(stream, "/Decode"),
            mask: mask)
    }

    static func colorSpace(_ value: qpdf_oh?, document: QPDFDocument) -> ImageColorSpace {
        guard let value else { return .missing }
        if let name = document.name(value) {
            return namedColorSpace(name)
        }
        let items = document.arrayItems(value)
        guard let first = items.first, let family = document.name(first) else { return .other("?") }
        switch family {
        case "/ICCBased":
            guard items.count > 1, let components = document.int(document.value(items[1], "/N")) else {
                return .other("ICCBased")
            }
            return .iccBased(components: components)
        case "/Indexed", "/I":
            return .indexed
        case "/Separation":
            return .separation
        case "/DeviceN":
            return .deviceN
        case "/Lab":
            return .lab
        default:
            return namedColorSpace(family)
        }
    }

    static func namedColorSpace(_ name: String) -> ImageColorSpace {
        switch name {
        case "/DeviceGray", "/G": .deviceGray
        case "/DeviceRGB", "/RGB": .deviceRGB
        case "/DeviceCMYK", "/CMYK": .deviceCMYK
        default: .other(String(name.dropFirst()))
        }
    }
}

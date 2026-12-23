import CQPDF
import Foundation

/// The qpdf + ImageIO engine (product decision P4): image XObjects reached from the pages are downsampled to the
/// settings' resolution and re-encoded as JPEG; text, vectors, links and forms are not touched; then qpdf's lossless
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
/// the mask would have to keep the image's size (ISO 32000-1, 11.6.5.3).
///
/// Soft masks: when an image is downsampled, its /SMask is downsampled to the same size in the one safe case (8-bit
/// DeviceGray, Flate or unfiltered, no /Decode other than [0 1], no /Matte), and written back as samples that qpdf
/// Flate-encodes on write, when that makes it smaller; a mask shared by several images is handled once, at the size
/// of the first. Other soft masks keep their size (`CompressionReport.softMasksKept`), as do explicit /Mask streams:
/// ISO 32000-1 allows it (8.9.6.3 and 11.6.5.3: the mask is mapped to the same unit square as the image, its size may
/// differ, except with /Matte). Files that need a password, carry restrictions or are signed are refused (P5); a
/// damaged file that qpdf repairs while reading it is compressed, with `CompressionReport.repaired`.
public struct QPDFImageEngine: PdfCompressionEngine {
    public let id = "qpdf-imageio"

    /// A re-encoded image replaces the original only when it is smaller than this fraction of the old stream.
    static let keepRatio = 0.9
    /// A resized soft mask is lossless at its image's new size, so any gain is kept: only « not smaller » keeps the
    /// old mask (the 10 % margin of `keepRatio` guards lossy JPEG re-encoding, not lossless masks). A smooth mask
    /// resampled by a non-integer factor can compress worse than the original: it is then kept (« never larger »).
    static let maskKeepRatio = 1.0
    /// Images with more samples than this (width × height × components) are left alone, to bound memory.
    static let maxSamples = 250_000_000
    /// Form XObjects nested deeper than this are not walked (the visited set already stops cycles).
    static let maxFormDepth = 32

    public init() {}

    /// The version of the linked qpdf library, for reports and the About box.
    public static var qpdfVersion: String { QPDFDocument.libraryVersion }

    /// Progress steps: one per image reached from the pages, (0, n) before the first. Cancellation is checked between
    /// images; a cancelled run throws `CancellationError` before qpdf writes `output`.
    @concurrent
    public func compress(input: URL, output: URL, settings: CompressionSettings,
                         progress: (@Sendable (Int, Int) -> Void)?) async throws -> CompressionReport {
        let preflight = try PDFPreflight.check(input)
        try Task.checkCancellation()
        let document = try QPDFDocument(job: QPDFDocument.cleanupJob(input: input, output: output))
        var report = CompressionReport()
        // qpdf repairs a damaged file as it reads it, and warns: checked right after the preflight's qpdf_read and
        // after the job's qpdfjob_create_qpdf (both read the original).
        report.repaired = preflight.repaired || !document.readWarnings.isEmpty
        report.warnings = Array((preflight.warnings.isEmpty ? document.readWarnings : preflight.warnings).prefix(20))

        let images = try Self.collectImages(document)
        document.releaseHandles()
        // A stable order, so that runs are reproducible.
        let ordered = images.sorted {
            ($0.key.number, $0.key.generation) < ($1.key.number, $1.key.generation)
        }
        var softMasks = SoftMasks()
        progress?(0, ordered.count)
        for (index, entry) in ordered.enumerated() {
            try Task.checkCancellation()
            let outcome = try Self.process(entry.key, maxSidePoints: entry.value, document: document,
                                           settings: settings, softMasks: &softMasks, warnings: &report.warnings)
            switch outcome {
            case .recoded:
                report.imagesRecoded += 1
            case .skipped(let reason):
                report.imagesSkipped[reason, default: 0] += 1
            }
            document.releaseHandles()
            progress?(index + 1, ordered.count)
        }
        report.softMasksDownsampled = softMasks.downsampled
        report.softMasksKept = softMasks.kept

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
    static func process(_ id: ObjectID, maxSidePoints: Double, document: QPDFDocument, settings: CompressionSettings,
                        softMasks: inout SoftMasks, warnings: inout [String]) throws -> ImageOutcome {
        let stream = document.object(id: id.number, generation: id.generation)
        let prepared: Prepared
        do {
            switch try prepare(stream, maxSidePoints: maxSidePoints, document: document, settings: settings) {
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
        let oldWidth = document.int(document.value(stream, "/Width")) ?? 0
        let oldHeight = document.int(document.value(stream, "/Height")) ?? 0
        try document.replaceWithJPEG(stream, data: result.data)
        try document.setInt(stream, "/Width", result.width)
        try document.setInt(stream, "/Height", result.height)
        try document.setInt(stream, "/BitsPerComponent", 8)
        // /ColorSpace is kept (an ICCBased reference included): the JPEG has the same number of components.
        if result.width < oldWidth || result.height < oldHeight {
            try downsampleSoftMask(of: stream, width: result.width, height: result.height, document: document,
                                   softMasks: &softMasks, warnings: &warnings)
        }
        return .recoded
    }

    // MARK: Soft masks

    /// The soft masks met so far: a mask shared by several images is handled once.
    struct SoftMasks {
        var seen = Set<ObjectID>()
        /// Masks downsampled to the size of their image.
        var downsampled = 0
        /// Masks left at their size although their image was downsampled (`CompressionReport.softMasksKept`).
        var kept = 0
    }

    /// Downsamples the /SMask of `image`, just re-encoded at `width` × `height`, to the same size when it is larger,
    /// in the safe case (`softMaskIsResamplable`) and when the result is smaller (its deflated samples under
    /// `maskKeepRatio` of the old stream); otherwise counts it as kept. Reading or resampling failures keep the mask (with
    /// a warning), which is legal; a failure while the stream is being replaced is thrown.
    ///
    /// A mask is marked as seen the first time an image reaches it: a mask shared by several images takes the size of
    /// the first one (images are visited by object number) and is not touched again. Its size may then differ from
    /// the other images', which ISO 32000-1 allows for a soft mask without /Matte (11.6.5.3).
    static func downsampleSoftMask(of image: qpdf_oh, width: Int, height: Int, document: QPDFDocument,
                                   softMasks: inout SoftMasks, warnings: inout [String]) throws {
        guard let mask = document.value(image, "/SMask"), document.isStream(mask) else { return }
        let id = document.objectID(mask)
        guard id.number != 0, softMasks.seen.insert(id).inserted else { return }
        let maskWidth = document.int(document.value(mask, "/Width")) ?? 0
        let maskHeight = document.int(document.value(mask, "/Height")) ?? 0
        // A mask already no larger than the new image has nothing to gain.
        guard maskWidth > width || maskHeight > height else { return }
        guard softMaskIsResamplable(mask, width: maskWidth, height: maskHeight, document: document) else {
            softMasks.kept += 1
            return
        }
        let resized: Data
        do {
            let oldLength = try document.streamData(mask, level: qpdf_dl_none).data.count
            let decoded = try document.streamData(mask, level: qpdf_dl_generalized)
            let unfiltered = !document.hasKey(mask, "/Filter")
            guard decoded.filtered || unfiltered, decoded.data.count >= maskWidth * maskHeight,
                  let samples = ImageRecoder.resizeGray(decoded.data, width: maskWidth, height: maskHeight,
                                                        newWidth: width, newHeight: height) else {
                softMasks.kept += 1
                return
            }
            // Keep the old mask unless the new one is clearly smaller once Flate-encoded, as qpdf will write it (zlib
            // here, qpdf's own level on write: an estimate for the comparison only).
            let deflated = try (samples as NSData).compressed(using: .zlib)
            guard Double(deflated.length) < Double(oldLength) * maskKeepRatio else {
                softMasks.kept += 1
                return
            }
            resized = samples
        } catch {
            if warnings.count < 20 {
                warnings.append("soft mask \(id.number) \(id.generation) left as it is: \(error)")
            }
            softMasks.kept += 1
            return
        }
        try document.replaceWithSamples(mask, data: resized)
        try document.setInt(mask, "/Width", width)
        try document.setInt(mask, "/Height", height)
        softMasks.downsampled += 1
    }

    /// The one case Plume resamples: an 8-bit DeviceGray mask, Flate-encoded (predictors included) or unfiltered,
    /// without /Matte, without /Decode or with the identity /Decode [0 1] (reportlab writes it on its soft masks; it
    /// stays valid on the resampled samples), of a sensible size.
    static func softMaskIsResamplable(_ mask: qpdf_oh, width: Int, height: Int, document: QPDFDocument) -> Bool {
        guard width > 0, height > 0, Double(width) * Double(height) <= Double(maxSamples),
              document.int(document.value(mask, "/BitsPerComponent")) == 8,
              document.bool(document.value(mask, "/ImageMask")) != true,
              decodeIsIdentity(document.value(mask, "/Decode"), document: document),
              !document.hasKey(mask, "/Matte") else { return false }
        switch document.name(document.value(mask, "/ColorSpace")) {
        case "/DeviceGray", "/G": break
        default: return false
        }
        let filters = imageProperties(mask, document: document).filters
        return filters.isEmpty || filters == ["FlateDecode"] || filters == ["Fl"]
    }

    /// True when a one-component /Decode is absent or [0 1] (the default mapping, ISO 32000-1, 8.9.5.2).
    static func decodeIsIdentity(_ decode: qpdf_oh?, document: QPDFDocument) -> Bool {
        guard let decode else { return true }
        let values = document.arrayItems(decode).compactMap { document.number($0) }
        return document.arrayItems(decode).count == 2 && values == [0, 1]
    }

    enum Prepared {
        case skip(SkipReason)
        case replace(ImageRecoder.Result, oldLength: Int)
    }

    static func prepare(_ stream: qpdf_oh, maxSidePoints: Double, document: QPDFDocument,
                        settings: CompressionSettings) throws -> Prepared {
        guard document.isStream(stream) else { return .skip(.invalid) }
        let properties = imageProperties(stream, document: document)
        if case .skip(let reason) = ImageEligibility.classify(properties, settings: settings) {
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

        let target = max(1, Int((maxSidePoints / 72 * settings.maxDPI).rounded(.up)))
        let downsample = Double(max(width, height)) > Double(target) * settings.downsampleTrigger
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
                                              quality: settings.jpegQuality)
        } else {
            let decoded = try document.streamData(stream, level: qpdf_dl_specialized)
            guard decoded.filtered || properties.filters.isEmpty else { return .skip(.decodeFailed) }
            recoded = ImageRecoder.recodeRaw(decoded.data, width: width, height: height, components: components,
                                             targetLongSide: downsample ? target : nil, quality: settings.jpegQuality)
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

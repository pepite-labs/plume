import Foundation
import PlumeMeasure
import Testing
@testable import PlumeEngine

/// The generated corpus (tools/corpus/make_corpus.py), when PLUME_CORPUS_DIR names it. With PLUME_REQUIRE_CORPUS set
/// (as in CI), a missing corpus is a failure instead of a skip.
enum Corpus {
    static let folder: URL? = {
        guard let path = ProcessInfo.processInfo.environment["PLUME_CORPUS_DIR"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }()

    static var required: Bool {
        ProcessInfo.processInfo.environment["PLUME_REQUIRE_CORPUS"].map { !$0.isEmpty } ?? false
    }

    /// The corpus file `name`, or nil (after recording an issue when the corpus is required).
    static func file(_ name: String) -> URL? {
        guard let folder else {
            if required { Issue.record("PLUME_REQUIRE_CORPUS is set but PLUME_CORPUS_DIR is not") }
            return nil
        }
        let url = folder.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            Issue.record("corpus file missing: \(name)")
            return nil
        }
        return url
    }

    /// The corpus manifest, or nil (after recording an issue when the corpus is required or the manifest is bad).
    static func manifest() -> CorpusManifest? {
        guard let folder else {
            if required { Issue.record("PLUME_REQUIRE_CORPUS is set but PLUME_CORPUS_DIR is not") }
            return nil
        }
        do {
            return try CorpusManifest.load(from: folder)
        } catch {
            Issue.record("corpus manifest: \(error)")
            return nil
        }
    }
}

/// A fresh temporary folder, removed by `remove()`.
struct WorkFolder {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("plume-corpus-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func file(_ name: String) -> URL { url.appendingPathComponent(name, isDirectory: false) }

    func names() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false)))
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

/// Corpus thresholds, set from the reference bench run (design/engine-comparison.md: run 51321548320, macOS 26.7.3
/// arm64) with a margin of at least about 25 % relative on ratios and 5 dB on PSNR, since the tests also run on the
/// Intel runner.
enum Thresholds {
    /// PSNR of page 1 (rendered at 144 dpi, box-averaged to 72 dpi) against the original, per preset. Measured
    /// minimums: Screen 42.9, E-mail 32.5, High quality 38.1 dB.
    static func minimumPSNR(_ preset: Preset) -> Double {
        switch preset {
        case .screen: 35
        case .email: 27
        case .highQuality: 32
        }
    }

    /// Screen preset, full corpus only: the largest accepted bytes out / bytes in. Measured: phone-photos 0.054,
    /// scan-colour 0.170, scan-grey 0.300, mixed-text-photos 0.114. smask-photo (added in M1, not benched yet): the
    /// manifest's provisional 0.40.
    static let screenMaxRatio: [String: Double] = [
        "phone-photos.pdf": 0.25,
        "scan-colour-300dpi.pdf": 0.30,
        "scan-grey-300dpi.pdf": 0.45,
        "mixed-text-photos.pdf": 0.20,
        "smask-photo.pdf": 0.40,
    ]
}

/// The qpdf + ImageIO engine on the corpus. Serialized: each test decodes large images, and PDFKit text extraction
/// runs on the main actor anyway.
@Suite(.serialized) struct CorpusTests {
    @Test func linkedQpdfVersion() {
        #expect(QPDFImageEngine.qpdfVersion == "12.4.4")
        #expect(QPDFLosslessEngine.qpdfVersion == "12.4.4")
    }

    /// The manifest outcomes that are refusals, and whether `error` is the one `expected` names.
    static let refusals: Set<String> = ["passwordRequired", "restricted", "signed", "unreadable"]

    static func isExpected(_ error: PlumeError, _ expected: String) -> Bool {
        switch (expected, error) {
        case ("passwordRequired", .passwordRequired), ("restricted", .restricted), ("signed", .signed),
             ("unreadable", .unreadable):
            true
        default:
            false
        }
    }

    /// The app's pipeline on every corpus file, for each preset: outcome as the manifest says (refusals included),
    /// original untouched, nothing saved unless at least 5 % smaller, and for a saved file: same pages, same text,
    /// PSNR above the floor, the Screen size thresholds, and `repaired` only where the manifest says so.
    @Test(arguments: Preset.allCases)
    func pipelineOnTheCorpus(preset: Preset) async throws {
        guard let manifest = Corpus.manifest() else { return }
        for name in manifest.fileNames {
            guard let entry = manifest.files[name], let source = Corpus.file(name) else { continue }
            let work = try WorkFolder()
            defer { work.remove() }
            let input = work.file(name)
            try FileManager.default.copyItem(at: source, to: input)
            let expected = entry.expected[preset.rawValue] ?? "any"
            let label = "\(name) (\(preset.rawValue))"

            let outcome: CompressionOutcome
            do {
                outcome = try await CompressionPipeline.run(input: input, settings: preset.settings,
                                                          engine: QPDFImageEngine())
            } catch let error as PlumeError {
                if !Self.isExpected(error, expected) {
                    Issue.record("\(label): \(error)")
                }
                #expect(try work.names() == [name], "\(label): nothing saved after an error")
                #expect(try Data(contentsOf: input) == Data(contentsOf: source), "\(label): original unchanged")
                continue
            }

            #expect(!Self.refusals.contains(expected), "\(label): should have been refused as \(expected)")
            #expect(try Data(contentsOf: input) == Data(contentsOf: source), "\(label): original unchanged")
            switch outcome {
            case .alreadyUnderTarget, .targetUnreachable:
                Issue.record("\(label): target-size outcome from a preset run: \(outcome)")
            case .alreadyOptimised(let before, let after):
                #expect(expected != "compressed", "\(label): expected compressed, got \(after) of \(before) bytes")
                #expect(try work.names() == [name], "\(label): nothing saved")
            case .compressed(let output, let before, let after, let report):
                // Files without images may gain more than 5 % from the lossless clean-up alone; a file whose
                // images are already efficient must not be saved.
                if expected == "alreadyOptimised" {
                    #expect(entry.images == 0, "\(label): expected already optimised, got \(after) of \(before)")
                }
                #expect(Double(after) <= Double(before) * (1 - CompressionPipeline.minimumSaving), "\(label)")
                #expect(try work.names() == [name, output.lastPathComponent], "\(label)")
                #expect(PDFInspector.pageCount(output) == entry.pages, "\(label): page count")
                #expect(report.repaired == (entry.repaired ?? false), "\(label): repaired \(report.warnings)")
                if entry.hasText {
                    let textIn = await PDFInspector.pageTexts(input)
                    let textOut = await PDFInspector.pageTexts(output)
                    #expect(textIn != nil && textIn == textOut, "\(label): text kept")
                }
                // A damaged original that qpdf repairs may be refused by Core Graphics: no reference render, so the
                // fidelity check is skipped for it (only for a file the manifest marks as repaired).
                if entry.repaired == true && PDFInspector.render(input) == nil {
                    print("note: \(label): Core Graphics cannot render the damaged original; PSNR not checked")
                } else {
                    let psnr = PDFInspector.psnr(original: input, output: output)
                    #expect((psnr ?? 0) >= Thresholds.minimumPSNR(preset), "\(label): PSNR \(psnr ?? -1)")
                }
                if expected == "compressed" && entry.images > 0 {
                    #expect(report.imagesRecoded > 0, "\(label): images re-encoded")
                }
                if preset == .screen, !manifest.small, let limit = Thresholds.screenMaxRatio[name] {
                    let ratio = Double(after) / Double(before)
                    #expect(ratio <= limit, "\(label): ratio \(ratio), limit \(limit)")
                }
            }
        }
    }

    /// Stronger presets never give a larger file on the photo and scan files.
    @Test(arguments: ["phone-photos.pdf", "scan-colour-300dpi.pdf", "scan-grey-300dpi.pdf"])
    func presetsAreOrderedBySize(name: String) async throws {
        guard let input = Corpus.file(name) else { return }
        let work = try WorkFolder()
        defer { work.remove() }
        var sizes: [Preset: Int64] = [:]
        for preset in Preset.allCases {
            let output = work.file("\(preset.rawValue).pdf")
            _ = try await QPDFImageEngine().compress(input: input, output: output, settings: preset.settings)
            sizes[preset] = try CompressionPipeline.fileSize(output)
        }
        let email = sizes[.email] ?? .max
        let screen = sizes[.screen] ?? .max
        let highQuality = sizes[.highQuality] ?? .max
        #expect(email <= screen, "\(name): e-mail \(email), screen \(screen)")
        #expect(screen <= highQuality, "\(name): screen \(screen), high quality \(highQuality)")
    }

    /// Gentler presets keep more of the page: SSIM of page 1 at 300 dpi (design/engine-comparison.md, « M1 metric »)
    /// is ordered High quality ≥ Screen ≥ E-mail. The 72-dpi PSNR did not give this order on scan-colour (the M0
    /// anomaly).
    @Test(arguments: ["phone-photos.pdf", "scan-colour-300dpi.pdf", "scan-grey-300dpi.pdf", "mixed-text-photos.pdf"])
    func ssimIsOrderedByPreset(name: String) async throws {
        guard let input = Corpus.file(name) else { return }
        let work = try WorkFolder()
        defer { work.remove() }
        var ssim: [Preset: Double] = [:]
        for preset in Preset.allCases {
            let output = work.file("\(preset.rawValue).pdf")
            _ = try await QPDFImageEngine().compress(input: input, output: output, settings: preset.settings)
            let fidelity = try #require(PDFInspector.fidelity(original: input, output: output), "\(name) \(preset)")
            ssim[preset] = fidelity.ssim
        }
        let email = ssim[.email] ?? 0
        let screen = ssim[.screen] ?? 0
        let highQuality = ssim[.highQuality] ?? 0
        #expect(highQuality >= screen, "\(name): high quality \(highQuality), screen \(screen)")
        #expect(screen >= email, "\(name): screen \(screen), e-mail \(email)")
        #expect(email > 0.5, "\(name): e-mail \(email)")
    }

    /// One image XObject of a page of the file: its /Width, and its soft mask's /Width and /Filter, if any.
    struct PlacedImage: Equatable {
        var width: Int
        var maskWidth: Int?
        var maskFilter: String?
    }

    /// The image XObjects named by each page's /Resources, page by page (keys in dictionary order).
    static func placedImages(_ url: URL) throws -> [PlacedImage] {
        let document = try QPDFDocument(reading: url)
        guard let pageCount = document.pageCount else { return [] }
        var result: [PlacedImage] = []
        for index in 0..<pageCount {
            guard let resources = document.inherited(document.page(index), "/Resources"),
                  let xobjects = document.value(resources, "/XObject") else { continue }
            for key in document.keys(xobjects) {
                guard let image = document.value(xobjects, key), document.isStream(image),
                      document.name(document.value(image, "/Subtype")) == "/Image" else { continue }
                let mask = document.value(image, "/SMask")
                result.append(PlacedImage(
                    width: document.int(document.value(image, "/Width")) ?? 0,
                    maskWidth: mask.flatMap { document.int(document.value($0, "/Width")) },
                    maskFilter: mask.flatMap { document.name(document.value($0, "/Filter")) }))
            }
        }
        return result
    }

    /// smask-photo.pdf: the soft mask shared by pages 1 and 2 either follows its downsampled image (same width, Flate
    /// again) or keeps its size when the resized samples would not be smaller (« never larger »: at the Screen size,
    /// 2000 → 1684 px, the smooth corpus mask compresses worse once resampled, CI run 51344446503); page 3's mask
    /// (/Decode [1 0]) always keeps its size; the report counts each mask once. With E-mail the gain is clear and the
    /// shared mask must be downsampled.
    @Test(arguments: Preset.allCases)
    func softMasksFollowTheirImage(preset: Preset) async throws {
        guard let manifest = Corpus.manifest(), let entry = manifest.files["smask-photo.pdf"],
              let input = Corpus.file("smask-photo.pdf") else { return }
        let work = try WorkFolder()
        defer { work.remove() }
        let output = work.file("out.pdf")
        let report = try await QPDFImageEngine().compress(input: input, output: output, settings: preset.settings)
        let before = try Self.placedImages(input)
        let after = try Self.placedImages(output)
        try #require(before.count == 3 && after.count == 3, "\(before) → \(after)")
        #expect(after.compactMap(\.maskWidth).count == entry.smaskImages)

        let sharedDownsampled = after[0].width < before[0].width
        let keptMaskImageDownsampled = after[2].width < before[2].width
        let sharedResized = after[0].maskWidth != before[0].maskWidth
        for page in [0, 1] {
            if sharedResized {
                #expect(after[page].maskWidth == after[page].width, "page \(page + 1): \(after[page])")
            } else {
                #expect(after[page].maskWidth == before[page].maskWidth, "page \(page + 1): \(after[page])")
            }
            #expect(after[page].maskFilter == "/FlateDecode", "page \(page + 1): \(after[page])")
        }
        #expect(!sharedResized || sharedDownsampled, "a mask is only resized with its image: \(before) → \(after)")
        #expect(after[2].maskWidth == before[2].maskWidth, "page 3: \(after[2])")

        if !manifest.small && preset != .highQuality {
            // 2000 px over A4 is above the Screen (1684 px) and E-mail (1123 px) targets.
            #expect(sharedDownsampled && keptMaskImageDownsampled, "\(before) → \(after)")
        }
        if !manifest.small && preset == .email {
            #expect(sharedResized, "E-mail: the shared mask must follow its image: \(before) → \(after)")
        }
        #expect(report.softMasksDownsampled == (sharedResized ? entry.smaskResamplable ?? 1 : 0), "\(report)")
        let keptShared = sharedDownsampled && !sharedResized ? 1 : 0
        #expect(report.softMasksKept == (keptMaskImageDownsampled ? 1 : 0) + keptShared, "\(report)")
        // Masks are not images of the report: recoded + skipped = the images reached from the pages.
        #expect(report.imagesRecoded + report.imagesSkipped.values.reduce(0, +) == entry.images, "\(report)")
        #expect(report.imagesSkipped[.decodeFailed] == nil, "\(report.warnings)")
        #expect(PDFInspector.pageCount(output) == entry.pages)
    }

    /// edge-cases.pdf: each image counted once (the shared one, the one in a Form, the inherited one), the cyclic
    /// Form handled, the skip reasons as the manifest says, and every eligible image re-encoded.
    @Test(arguments: Preset.allCases)
    func edgeCaseSkipCountsMatchTheManifest(preset: Preset) async throws {
        guard let manifest = Corpus.manifest(), let entry = manifest.files["edge-cases.pdf"],
              let input = Corpus.file("edge-cases.pdf") else { return }
        let work = try WorkFolder()
        defer { work.remove() }
        let output = work.file("out.pdf")
        let report = try await QPDFImageEngine().compress(input: input, output: output, settings: preset.settings)

        for reason in manifest.skipReasons {
            guard let skip = SkipReason(rawValue: reason) else {
                Issue.record("unknown skip reason in the manifest: \(reason)")
                continue
            }
            #expect(report.imagesSkipped[skip, default: 0] == (entry.skipCounts?[reason] ?? 0), "\(reason)")
        }
        let seen = report.imagesRecoded + report.imagesSkipped.values.reduce(0, +)
        #expect(seen == entry.images, "every image once: \(report)")
        #expect(report.imagesRecoded == entry.eligibleImages, "\(report)")
        #expect(report.imagesSkipped[.decodeFailed] == nil, "\(report.warnings)")
        #expect(PDFInspector.pageCount(output) == entry.pages)
        let psnr = PDFInspector.psnr(original: input, output: output)
        #expect((psnr ?? 0) >= Thresholds.minimumPSNR(preset), "PSNR \(psnr ?? -1)")
    }

    @Test(arguments: [("encrypted.pdf", PlumeError.passwordRequired), ("restricted.pdf", PlumeError.restricted),
                      ("signed.pdf", PlumeError.signed)])
    func protectedFilesAreRefused(name: String, error: PlumeError) async throws {
        guard let input = Corpus.file(name) else { return }
        let work = try WorkFolder()
        defer { work.remove() }
        let engines: [any PdfCompressionEngine] = [QPDFImageEngine(), QPDFLosslessEngine(), PdfKitEngine()]
        for engine in engines {
            let output = work.file("\(engine.id).pdf")
            await #expect(throws: error, "\(engine.id)") {
                _ = try await engine.compress(input: input, output: output, settings: Preset.screen.settings)
            }
            #expect(!FileManager.default.fileExists(atPath: output.path(percentEncoded: false)), "\(engine.id)")
        }
    }

    /// Not a PDF, or cut before its page tree: every engine refuses it as unreadable (never a crash), and nothing is
    /// written.
    @Test(arguments: ["truncated.pdf", "not-a-pdf.pdf"])
    func unreadableFilesAreRefused(name: String) async throws {
        guard let input = Corpus.file(name) else { return }
        let work = try WorkFolder()
        defer { work.remove() }
        let engines: [any PdfCompressionEngine] = [QPDFImageEngine(), QPDFLosslessEngine(), PdfKitEngine()]
        for engine in engines {
            let output = work.file("\(engine.id).pdf")
            do {
                _ = try await engine.compress(input: input, output: output, settings: Preset.screen.settings)
                Issue.record("\(name) \(engine.id): should have been refused")
            } catch let error as PlumeError {
                guard case .unreadable = error else {
                    Issue.record("\(name) \(engine.id): \(error)")
                    continue
                }
            }
            #expect(!FileManager.default.fileExists(atPath: output.path(percentEncoded: false)), "\(engine.id)")
        }
    }

    /// damaged-xref.pdf: qpdf rebuilds the xref table while reading it; the preflight and the engine report the file
    /// as repaired, and the output keeps its pages. An undamaged file is not reported as repaired.
    @Test func damagedFileIsRepaired() async throws {
        guard let input = Corpus.file("damaged-xref.pdf"), let clean = Corpus.file("phone-photos.pdf") else { return }
        let preflight = try PDFPreflight.check(input)
        #expect(preflight.repaired, "\(preflight.warnings)")
        #expect(try PDFPreflight.check(clean).repaired == false)
        let work = try WorkFolder()
        defer { work.remove() }
        let output = work.file("out.pdf")
        let report = try await QPDFImageEngine().compress(input: input, output: output,
                                                          settings: Preset.screen.settings)
        #expect(report.repaired, "\(report.warnings)")
        #expect(!report.warnings.isEmpty)
        #expect(report.imagesRecoded == 2, "\(report)")
        #expect(PDFInspector.pageCount(output) == 2)
    }

    /// An empty signature field with /SigFlags 1 is not a signature: the file is not refused.
    @Test func emptySignatureFieldIsNotRefused() async throws {
        guard let input = Corpus.file("unsigned-signature-field.pdf") else { return }
        try PDFPreflight.check(input)
        let work = try WorkFolder()
        defer { work.remove() }
        let output = work.file("out.pdf")
        _ = try await QPDFImageEngine().compress(input: input, output: output, settings: Preset.screen.settings)
        #expect(PDFInspector.pageCount(output) == 1)
    }

    /// The PDFKit baseline only has to open and keep the page count, on the ordinary corpus files.
    @Test(arguments: ["phone-photos.pdf", "mixed-text-photos.pdf", "scan-grey-300dpi.pdf"])
    func pdfKitBaselineKeepsPages(name: String) async throws {
        guard let input = Corpus.file(name) else { return }
        let work = try WorkFolder()
        defer { work.remove() }
        let output = work.file("out.pdf")
        _ = try await PdfKitEngine().compress(input: input, output: output, settings: Preset.screen.settings)
        #expect(PDFInspector.pageCount(output) == PDFInspector.pageCount(input))
    }

    @Test(arguments: ["text-only.pdf", "vector-only.pdf", "mixed-text-photos.pdf", "edge-cases.pdf"])
    func losslessRewriteKeepsPages(name: String) async throws {
        guard let input = Corpus.file(name) else { return }
        let work = try WorkFolder()
        defer { work.remove() }
        let output = work.file("out.pdf")
        _ = try await QPDFLosslessEngine().compress(input: input, output: output, settings: Preset.screen.settings)
        let pagesIn = PDFInspector.pageCount(input)
        #expect(pagesIn != nil)
        #expect(PDFInspector.pageCount(output) == pagesIn)
    }
}

import CoreGraphics
import Darwin
import Foundation

/// The result of compressing one file.
public enum CompressionOutcome: Equatable, Sendable {
    /// The lighter file was saved as `output`, next to the original.
    case compressed(output: URL, before: Int64, after: Int64, report: CompressionReport)
    /// The saving was below `CompressionPipeline.minimumSaving`: nothing was saved (product decision P5).
    case alreadyOptimised(before: Int64, bestAfter: Int64)
    /// Target-size mode: the original is already at most `target` bytes; nothing was written (product decision P6).
    case alreadyUnderTarget(before: Int64, target: Int64)
    /// Target-size mode: even the quality floor (`TargetSize.floor`) did not fit under `target` bytes; nothing was
    /// saved (product decision P6). `smallestBytes` is the size of the smallest attempt (the floor included), at
    /// least `CompressionPipeline.minimumSaving` smaller than the original (otherwise the outcome is
    /// `.alreadyOptimised`).
    case targetUnreachable(before: Int64, target: Int64, smallestBytes: Int64)
}

/// The progress of one file: steps done out of steps in all, and, in target-size mode, the attempt being made
/// (1, 2, …; nil for a preset). `done` never goes back for one file, across attempts included.
public struct CompressionProgress: Equatable, Sendable {
    public var done: Int
    public var total: Int
    public var attempt: Int?

    public init(done: Int, total: Int, attempt: Int? = nil) {
        self.done = done
        self.total = total
        self.attempt = attempt
    }
}

/// Runs an engine on one file with the product's safety rules (product decision P5):
/// the original is never opened for writing; the engine writes to a temporary folder on the same volume; the output
/// must open and keep the page count; it is kept only when it is at least `minimumSaving` smaller; and it is moved
/// next to the original under the first free "(compressed)" name, without ever replacing an existing file.
public enum CompressionPipeline {
    /// The smallest saving worth a new file: 5 %.
    public static let minimumSaving = 0.05

    /// Compresses `input` with `settings` (a preset's: `Preset.settings`). `progress` is passed to the engine
    /// (steps done, steps in all). The result is named with `label` (« (compressed) » in the app language).
    @concurrent
    public static func run(input: URL, settings: CompressionSettings, engine: any PdfCompressionEngine,
                           label: OutputNaming.Label = .english,
                           progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> CompressionOutcome {
        try await run(input: input, settings: settings, engine: engine, label: label, progress: progress,
                      pageCounter: { pageCount($0) })
    }

    /// Same as `run(input:settings:engine:progress:)`, with the page counters of the safety check injected (tests).
    /// `originalPageCounter` is used only when `pageCounter` cannot open the original: Core Graphics may refuse a
    /// damaged file that qpdf repairs (`CompressionReport.repaired`), so qpdf counts its pages instead.
    @concurrent
    static func run(input: URL, settings: CompressionSettings, engine: any PdfCompressionEngine,
                    label: OutputNaming.Label = .english,
                    progress: (@Sendable (Int, Int) -> Void)? = nil,
                    pageCounter: @Sendable (URL) -> Int?,
                    originalPageCounter: @Sendable (URL) -> Int? = { CompressionPipeline.qpdfPageCount($0) })
        async throws -> CompressionOutcome {
        let before = try fileSize(input)
        let workFolder = try makeWorkFolder(for: input)
        defer { try? FileManager.default.removeItem(at: workFolder) }
        let temporary = workFolder.appendingPathComponent("output.pdf", isDirectory: false)

        let (report, after) = try await checkedCompress(input: input, output: temporary, settings: settings,
                                                        engine: engine, progress: progress,
                                                        pageCounter: pageCounter,
                                                        originalPageCounter: originalPageCounter)

        // Never larger: keep the result only if it saves at least `minimumSaving`.
        if !savesEnough(after, before: before) {
            return .alreadyOptimised(before: before, bestAfter: after)
        }

        try Task.checkCancellation()
        let output = try publish(temporary, nextTo: input, label: label)
        return .compressed(output: output, before: before, after: after, report: report)
    }

    /// Compresses `input` with `mode`: a preset or explicit settings (`run(input:settings:engine:progress:)`), or a
    /// target size (`TargetSize.run`, which tries several settings and publishes only the best fitting result).
    /// The result is named with `label`.
    @concurrent
    public static func run(input: URL, mode: CompressionMode, engine: any PdfCompressionEngine,
                           label: OutputNaming.Label = .english,
                           progress: (@Sendable (CompressionProgress) -> Void)? = nil) async throws
        -> CompressionOutcome {
        let settings: CompressionSettings
        switch mode {
        case .preset(let preset):
            settings = preset.settings
        case .custom(let custom):
            settings = custom
        case .targetSize(let bytes):
            return try await TargetSize.run(input: input, target: bytes, engine: engine, label: label,
                                            progress: progress).outcome
        }
        var stepProgress: (@Sendable (Int, Int) -> Void)?
        if let progress {
            stepProgress = { done, total in progress(CompressionProgress(done: done, total: total)) }
        }
        return try await run(input: input, settings: settings, engine: engine, label: label, progress: stepProgress)
    }

    /// True when `after` bytes save at least `minimumSaving` of `before` (product decision P5).
    static func savesEnough(_ after: Int64, before: Int64) -> Bool {
        Double(after) <= Double(before) * (1 - minimumSaving)
    }

    /// A new temporary folder on the volume of `input` (so that the final move is a rename). The caller removes it.
    static func makeWorkFolder(for input: URL) throws -> URL {
        do {
            return try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                               appropriateFor: input, create: true)
        } catch {
            throw PlumeError.cannotSave(error.localizedDescription)
        }
    }

    /// Runs `engine` once from `input` into `output` (in a work folder), then applies the safety check: the result
    /// must open (in Core Graphics) and keep every page. Returns the engine's report and the size of `output`.
    /// Checks for cancellation before and after the engine.
    static func checkedCompress(input: URL, output: URL, settings: CompressionSettings,
                                engine: any PdfCompressionEngine, progress: (@Sendable (Int, Int) -> Void)?,
                                pageCounter: @Sendable (URL) -> Int?,
                                originalPageCounter: @Sendable (URL) -> Int?) async throws
        -> (report: CompressionReport, bytes: Int64) {
        try Task.checkCancellation()
        let report = try await engine.compress(input: input, output: output, settings: settings,
                                               progress: progress)
        try Task.checkCancellation()

        guard let pagesIn = pageCounter(input) ?? originalPageCounter(input) else {
            throw PlumeError.unreadable("the original could not be opened to check the result")
        }
        guard FileManager.default.fileExists(atPath: output.path(percentEncoded: false)),
              let pagesOut = pageCounter(output), pagesOut == pagesIn, pagesOut > 0 else {
            throw PlumeError.outputInvalid
        }
        return (report, try fileSize(output))
    }

    /// The number of pages Core Graphics sees, or nil when it cannot open the file. Core Graphics rather than PDFKit,
    /// so that the check never depends on PDFKit's actor isolation. The document never leaves this call.
    static func pageCount(_ url: URL) -> Int? {
        guard let document = CGPDFDocument(url as CFURL) else { return nil }
        return document.numberOfPages
    }

    /// The number of pages qpdf sees (repairing the file if needed), or nil when it cannot read the file. The qpdf
    /// document never leaves this call.
    static func qpdfPageCount(_ url: URL) -> Int? {
        guard let document = try? QPDFDocument(reading: url) else { return nil }
        return document.pageCount
    }

    static func fileSize(_ url: URL) throws -> Int64 {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
            guard let size = attributes[.size] as? NSNumber else {
                throw PlumeError.unreadable("no file size")
            }
            return size.int64Value
        } catch let error as PlumeError {
            throw error
        } catch {
            throw PlumeError.unreadable(error.localizedDescription)
        }
    }

    /// Moves `temporary` to the first free candidate name next to `input` (named with `label`). Each move is
    /// exclusive (it fails instead of replacing a file that appeared in the meantime), so an existing file is never
    /// overwritten.
    static func publish(_ temporary: URL, nextTo input: URL, label: OutputNaming.Label = .english) throws -> URL {
        for candidate in OutputNaming.candidates(for: input, label: label) {
            let result = moveExclusive(from: temporary, to: candidate)
            switch result {
            case 0:
                return candidate
            case EEXIST:
                continue
            default:
                throw PlumeError.cannotSave(strerror(result).map { String(cString: $0) } ?? "errno \(result)")
            }
        }
        throw PlumeError.tooManyNames
    }

    /// 0 on success, otherwise an errno value (EEXIST when `destination` exists).
    static func moveExclusive(from source: URL, to destination: URL) -> Int32 {
        let result = renameExclusive(from: source, to: destination)
        guard result == ENOTSUP || result == EINVAL else { return result }
        // Some file systems (network shares, FAT) do not support RENAME_EXCL: fall back to a hard link, which also
        // fails with EEXIST when the destination exists, then drop the temporary name.
        let linked = source.withUnsafeFileSystemRepresentation { from -> Int32 in
            destination.withUnsafeFileSystemRepresentation { to -> Int32 in
                guard let from, let to else { return EINVAL }
                return link(from, to) == 0 ? 0 : errno
            }
        }
        if linked == 0 {
            try? FileManager.default.removeItem(at: source)
        }
        return linked
    }

    private static func renameExclusive(from source: URL, to destination: URL) -> Int32 {
        source.withUnsafeFileSystemRepresentation { from -> Int32 in
            destination.withUnsafeFileSystemRepresentation { to -> Int32 in
                guard let from, let to else { return EINVAL }
                return renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
            }
        }
    }
}

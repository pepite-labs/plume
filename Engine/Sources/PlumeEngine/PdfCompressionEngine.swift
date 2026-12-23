import Foundation

/// A way of making a PDF file lighter. An engine reads `input` and writes a complete PDF to `output`; it never
/// writes to `input`. The never-larger rule, the safety check and the final name are applied by
/// `CompressionPipeline`, not by the engine.
///
/// Engines do heavy, blocking work: `compress` is `@concurrent`, so it never runs on the caller's actor.
public protocol PdfCompressionEngine: Sendable {
    /// A stable identifier, for reports and the benchmark ("qpdf-imageio", "pdfkit", …).
    var id: String { get }

    /// Writes the lighter PDF to `output` with `settings`. `progress`, when given, is called with (steps done,
    /// steps in all) as the work advances, from the engine's own task (not on the main actor); an engine without
    /// steps may never call it.
    @concurrent
    func compress(input: URL, output: URL, settings: CompressionSettings,
                  progress: (@Sendable (Int, Int) -> Void)?) async throws -> CompressionReport
}

extension PdfCompressionEngine {
    /// `compress(input:output:settings:progress:)` without progress reports.
    @concurrent
    public func compress(input: URL, output: URL, settings: CompressionSettings) async throws -> CompressionReport {
        try await compress(input: input, output: output, settings: settings, progress: nil)
    }
}

/// Errors reported by the engine and the pipeline. The app turns them into user-facing messages.
public enum PlumeError: Error, Equatable, Sendable {
    /// The file needs a password to open (qpdf `qpdf_e_password`). Plume does not ask for passwords in M1.
    case passwordRequired
    /// The file opens without a password but is encrypted (usually with restrictions set by its author: editing,
    /// printing, copying). Plume does not rewrite it (product decision P5).
    case restricted
    /// The file carries a digital signature: rewriting it would invalidate the signature (product decision P5).
    case signed
    /// The file is not a PDF, or it is too damaged to be read (a file qpdf can repair is not refused: see
    /// `CompressionReport.repaired`). The text is for logs, not for the user.
    case unreadable(String)
    /// The engine failed while processing a readable file.
    case engine(String)
    /// The engine's output failed the safety check (it does not open, or the page count changed).
    case outputInvalid
    /// Every candidate name next to the original is taken.
    case tooManyNames
    /// The result could not be saved next to the original (permissions, full disk, …).
    case cannotSave(String)
}

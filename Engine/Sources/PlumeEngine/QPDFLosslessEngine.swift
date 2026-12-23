import CQPDF
import Foundation

/// A lossless qpdf rewrite (object streams, Flate streams recompressed at level 9, deterministic /ID); images are
/// not touched and `settings` is ignored (no progress steps). It was the M0 stand-in engine; it stays as a reference
/// in the benchmark (what the lossless clean-up alone gains). Files that need a password, carry restrictions or are
/// signed are refused (product decision P5).
public struct QPDFLosslessEngine: PdfCompressionEngine {
    public let id = "qpdf-lossless"

    public init() {}

    /// The version of the linked qpdf library.
    public static var qpdfVersion: String { QPDFDocument.libraryVersion }

    @concurrent
    public func compress(input: URL, output: URL, settings: CompressionSettings,
                         progress: (@Sendable (Int, Int) -> Void)?) async throws -> CompressionReport {
        let preflight = try PDFPreflight.check(input)
        let json = try QPDFDocument.cleanupJob(input: input, output: output)
        try Task.checkCancellation()
        // Exit codes from qpdf's Constants.h (qpdf_exit_code_e): 0 success, 2 error, 3 warnings (output written).
        let exitCode = qpdfjob_run_from_json(json)
        switch exitCode {
        case 0:
            return CompressionReport(repaired: preflight.repaired, warnings: preflight.warnings)
        case 3:
            return CompressionReport(repaired: preflight.repaired,
                                     warnings: preflight.warnings + ["qpdf reported warnings while rewriting the file"])
        default:
            throw PlumeError.engine("qpdf exited with code \(exitCode)")
        }
    }
}

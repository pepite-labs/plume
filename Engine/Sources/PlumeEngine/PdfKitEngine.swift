import Foundation
import PDFKit

/// Baseline for the engine comparison: PDFKit's own image optimisation, `PDFDocument.write(to:withOptions:)` with
/// `.saveImagesAsJPEGOption` and `.optimizeImagesForScreenOption` (both macOS 13.4+ per Apple's documentation, read
/// 2026-12-23, so available on every supported system). PDFKit has no resolution or quality setting, so `settings`
/// is ignored. No per-image report and no progress steps. Files that need a password, carry restrictions or are
/// signed are refused, as with the other engines (P5).
///
/// PDFKit's thread safety is not documented, so the document is created, written and released on the main actor,
/// in one call. That is acceptable for a baseline used by the benchmark and the tests, not for the app's engine.
public struct PdfKitEngine: PdfCompressionEngine {
    public let id = "pdfkit"

    public init() {}

    @concurrent
    public func compress(input: URL, output: URL, settings: CompressionSettings,
                         progress: (@Sendable (Int, Int) -> Void)?) async throws -> CompressionReport {
        let preflight = try PDFPreflight.check(input)
        try Task.checkCancellation()
        guard try await Self.write(input: input, output: output) else {
            throw PlumeError.engine("PDFKit could not write the file")
        }
        return CompressionReport(repaired: preflight.repaired, warnings: preflight.warnings)
    }

    @MainActor
    static func write(input: URL, output: URL) throws -> Bool {
        guard let document = PDFDocument(url: input) else {
            throw PlumeError.unreadable("PDFKit could not open the file")
        }
        let options: [PDFDocumentWriteOption: Any] = [
            .saveImagesAsJPEGOption: true,
            .optimizeImagesForScreenOption: true,
        ]
        return document.write(to: output, withOptions: options)
    }
}

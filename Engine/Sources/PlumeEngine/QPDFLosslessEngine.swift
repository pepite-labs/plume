import CQPDF
import Foundation

/// M0 stand-in engine: a lossless qpdf rewrite (object streams, Flate recompressed at level 9, deterministic ID).
/// Images are not touched and the preset is ignored. It proves the qpdf build and its C API from Swift until the
/// qpdf + ImageIO engine replaces it. Encrypted files are refused (product decision P5).
public struct QPDFLosslessEngine: PdfCompressionEngine {
    public let id = "qpdf-lossless"

    public init() {}

    /// The version of the linked qpdf library, for reports and the About box.
    public static var qpdfVersion: String {
        guard let version = qpdf_get_qpdf_version() else { return "unknown" }
        return String(cString: version)
    }

    @concurrent
    public func compress(input: URL, output: URL, preset: Preset) async throws -> CompressionReport {
        try Self.refuseEncrypted(input)

        let job: [String: String] = [
            "inputFile": input.path(percentEncoded: false),
            "outputFile": output.path(percentEncoded: false),
            "objectStreams": "generate",
            "recompressFlate": "",
            "compressionLevel": "9",
            "deterministicId": "",
        ]
        let data = try JSONSerialization.data(withJSONObject: job, options: [.sortedKeys, .withoutEscapingSlashes])
        guard let json = String(data: data, encoding: .utf8) else {
            throw PlumeError.engine("the qpdf job could not be encoded")
        }
        try Task.checkCancellation()
        // Exit codes from qpdf's Constants.h (qpdf_exit_code_e): 0 success, 2 error, 3 warnings (output written).
        let exitCode = qpdfjob_run_from_json(json)
        switch exitCode {
        case 0:
            return CompressionReport()
        case 3:
            return CompressionReport(warnings: ["qpdf reported warnings while rewriting the file"])
        default:
            throw PlumeError.engine("qpdf exited with code \(exitCode)")
        }
    }

    /// Opens the file with the qpdf C API (without a password) and throws `.encrypted` when it is encrypted or needs
    /// a password, `.unreadable` when qpdf cannot read it.
    static func refuseEncrypted(_ input: URL) throws {
        var handle: qpdf_data? = qpdf_init()
        defer { qpdf_cleanup(&handle) }
        guard let qpdf = handle else {
            throw PlumeError.engine("qpdf_init failed")
        }
        qpdf_silence_errors(qpdf)
        _ = input.withUnsafeFileSystemRepresentation { path in
            qpdf_read(qpdf, path, nil)
        }
        if qpdf_has_error(qpdf) != 0 {
            let error = qpdf_get_error(qpdf)
            if qpdf_get_error_code(qpdf, error) == qpdf_e_password {
                throw PlumeError.encrypted
            }
            let text = qpdf_get_error_full_text(qpdf, error).map { String(cString: $0) } ?? "unknown qpdf error"
            throw PlumeError.unreadable(text)
        }
        if qpdf_is_encrypted(qpdf) != 0 {
            throw PlumeError.encrypted
        }
    }
}

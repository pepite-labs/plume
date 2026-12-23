import Foundation
import Observation
import PlumeEngine

/// The state of the main window: the chosen preset and the file being compressed (main actor, by the target's
/// default isolation). The heavy work runs in `CompressionPipeline.run`, which is `@concurrent`.
@Observable
final class CompressionModel {
    enum State {
        case idle
        case working(fileName: String)
        case done(CompressionOutcome, fileName: String)
        case failed(fileName: String, error: PlumeError?)
    }

    var preset: Preset = .default
    private(set) var state: State = .idle

    /// The qpdf + ImageIO engine (product decision P4; confirmed or changed by the M0 engine comparison).
    private let engine: any PdfCompressionEngine = QPDFImageEngine()

    var isWorking: Bool {
        if case .working = state { return true }
        return false
    }

    /// The saved file, when the last run produced one.
    var savedFile: URL? {
        if case .done(.compressed(let output, _, _, _), _) = state { return output }
        return nil
    }

    func compress(_ url: URL) async {
        guard !isWorking else { return }
        let fileName = url.lastPathComponent
        state = .working(fileName: fileName)
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing { url.stopAccessingSecurityScopedResource() }
        }
        do {
            let outcome = try await CompressionPipeline.run(input: url, settings: preset.settings, engine: engine)
            state = .done(outcome, fileName: fileName)
        } catch {
            state = .failed(fileName: fileName, error: error as? PlumeError)
        }
    }

    /// The one-line summary shown under the controls (empty when idle).
    var statusText: String {
        switch state {
        case .idle:
            return ""
        case .working(let fileName):
            return String(localized: "Compressing \(fileName)…")
        case .done(.compressed(let output, let before, let after, let report), let fileName):
            let saving = before > 0 ? Double(after - before) / Double(before) : 0
            let beforeText = before.formatted(.byteCount(style: .file))
            let afterText = after.formatted(.byteCount(style: .file))
            let savingText = saving.formatted(.percent.precision(.fractionLength(0)))
            let outputName = output.lastPathComponent
            let result = String(localized: "\(fileName): \(beforeText) → \(afterText) (\(savingText)). Saved as “\(outputName)”.")
            guard report.repaired else { return result }
            let note = String(
                localized: "Note: the original file was damaged; Plume repaired it in the compressed copy.")
            return result + " " + note
        case .done(.alreadyOptimised, let fileName):
            return String(localized: "\(fileName) is already optimised; nothing was saved.")
        case .done(.alreadyUnderTarget(_, let target), let fileName):
            let targetText = target.formatted(.byteCount(style: .file))
            return String(localized: "\(fileName) is already under \(targetText); nothing was saved.")
        case .done(.targetUnreachable(_, let target, let smallest), let fileName):
            // Iteration 4 turns « N MB » into N × 1 000 000 bytes (decimal MB, as `.byteCount(style: .file)` shows).
            let targetText = target.formatted(.byteCount(style: .file))
            var smallestText = smallest.formatted(.byteCount(style: .file))
            if smallestText == targetText {
                // « could not reach 10 MB …; the smallest … is 10 MB » would contradict itself: show the smallest size
                // in MB with two decimals, rounded up (it is always larger than the target).
                let megabytes = Measurement(value: Double(smallest) / 1_000_000, unit: UnitInformationStorage.megabytes)
                smallestText = megabytes.formatted(.measurement(
                    width: .abbreviated, usage: .asProvided,
                    numberFormatStyle: .number.precision(.fractionLength(2)).rounded(rule: .up)))
            }
            return String(localized: "\(fileName): could not reach \(targetText) without too much quality loss; the smallest acceptable result is \(smallestText). Nothing was saved.")
        case .failed(let fileName, let error):
            let reason = Self.reason(for: error)
            return String(localized: "Plume could not process \(fileName): \(reason)")
        }
    }

    private static func reason(for error: PlumeError?) -> String {
        guard let error else {
            return String(localized: "an unexpected error occurred.")
        }
        switch error {
        case .passwordRequired:
            return String(localized: "the file needs a password to open. Plume does not open password-protected files.")
        case .restricted:
            return String(localized: "the file is encrypted by its author, so Plume leaves it as it is.")
        case .signed:
            return String(localized: "the file is digitally signed, and compressing it would invalidate the signature.")
        case .unreadable:
            return String(localized: "the file is not a PDF, or it is too damaged to be read.")
        case .outputInvalid:
            return String(localized: "the result did not pass the safety check, so nothing was saved.")
        case .tooManyNames:
            return String(localized: "there are too many compressed copies next to the original.")
        case .cannotSave:
            return String(localized: "the result could not be saved next to the original.")
        case .engine:
            return String(localized: "an unexpected error occurred.")
        }
    }
}

import Foundation
import Observation
import PlumeEngine

/// The state of the main window: the queue's files and their results (main actor, by the target's default
/// isolation). It wraps `CompressionQueue`, which compresses the files one after the other off the main actor, and
/// mirrors its events. Owned by `AppDelegate`, so that files can also be added from outside the window.
@Observable
final class CompressionModel {
    /// One file of the queue, as the window shows it.
    nonisolated struct Row: Identifiable, Sendable {
        let id: CompressionQueue.ItemID
        let input: URL
        var state: CompressionQueue.ItemState

        var fileName: String { input.lastPathComponent }

        /// 0, 1, 2… in the order the files were added (the accessibility identifiers `row-<n>`, …).
        var index: Int { id.rawValue }

        /// The saved file, when this file was compressed.
        var savedFile: URL? {
            if case .done(.compressed(let output, _, _, _)) = state { return output }
            return nil
        }

        /// Steps done and steps in all while the file is being compressed ((0, 0) before the first report), and the
        /// attempt in target-size mode; nil in any other state.
        var progress: (done: Int, total: Int, attempt: Int?)? {
            if case .working(let done, let total, let attempt) = state { return (done, total, attempt) }
            return nil
        }
    }

    private(set) var rows: [Row] = []
    /// The queue's summary when it last became idle; nil before the first file finished.
    private(set) var lastSummary: CompressionQueue.Summary? = nil

    private let queue: CompressionQueue
    @ObservationIgnored private var listener: Task<Void, Never>?
    /// The last `add` or `cancelAll` call: each one waits for the previous one, so they reach the queue in order.
    @ObservationIgnored private var lastAdd: Task<Void, Never>?

    /// `label` names the compressed files (« (compressed) » in the app language: `outputLabel`).
    init(engine: any PdfCompressionEngine, label: OutputNaming.Label = CompressionModel.outputLabel) {
        let queue = CompressionQueue(engine: engine, label: label)
        self.queue = queue
        let events = queue.events
        listener = Task { [weak self] in
            for await event in events {
                self?.apply(event)
            }
        }
    }

    /// True while a file is waiting or being compressed.
    var isRunning: Bool {
        rows.contains { !$0.state.isFinal }
    }

    /// Appends `urls` to the queue, all compressed with `mode`; also while the queue is running.
    func add(_ urls: [URL], mode: CompressionMode) {
        guard !urls.isEmpty else { return }
        let queue = self.queue
        let previous = lastAdd
        lastAdd = Task {
            await previous?.value
            await queue.add(urls, mode: mode)
        }
    }

    /// Cancels the file being compressed and every file waiting (nothing is saved for them).
    func cancelAll() {
        let queue = self.queue
        let previous = lastAdd
        // Chained like `add`: files given before the click are cancelled too, files given after it are not.
        lastAdd = Task {
            await previous?.value
            await queue.cancelAll()
        }
    }

    private func apply(_ event: CompressionQueue.QueueEvent) {
        switch event {
        case .added(let item):
            rows.append(Row(id: item.id, input: item.input, state: item.state))
            // The summary of an earlier batch is stale until the queue is idle again.
            lastSummary = nil
        case .changed(let id, let state):
            if let index = rows.firstIndex(where: { $0.id == id }) {
                rows[index].state = state
            }
        case .idle(let summary):
            lastSummary = summary
        }
    }

    // MARK: Texts

    /// The suffix of the compressed files in the app language (product decision P7): « (compressed) »,
    /// « (compressé) », « (gecomprimeerd) », then « (compressed 2) »… The engine falls back to English if a
    /// translation could not be part of a file name.
    nonisolated static var outputLabel: OutputNaming.Label {
        OutputNaming.Label(first: String(localized: "(compressed)"),
                           numbered: { number in String(localized: "(compressed \(number))") })
    }

    /// The app's language (the first of its localisations the user prefers), for formats that must agree with the
    /// translated words around them.
    nonisolated static var appLocale: Locale {
        Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
    }

    /// The status line of one row: waiting, compressing (« Attempt k » in target-size mode), or its result.
    func statusText(for row: Row) -> String {
        switch row.state {
        case .pending:
            return String(localized: "Waiting…")
        case .working(_, _, let attempt):
            if let attempt {
                return String(localized: "Attempt \(attempt)")
            }
            return String(localized: "Compressing…")
        case .done(let outcome):
            return Self.resultText(outcome)
        case .failed(let error):
            return String(localized: "Not processed: \(Self.reason(for: error))")
        case .cancelled:
            return String(localized: "Cancelled; nothing was saved.")
        }
    }

    /// The summary under the queue once it is idle, for example « 3 compressed, 1 already optimised, 1 not
    /// processed — 42 MB saved »; nil while files are waiting or being compressed, or when the queue is empty.
    /// Each count is a catalog string with plural variations.
    var summaryText: String? {
        guard !rows.isEmpty, !isRunning, let summary = lastSummary else { return nil }
        var parts: [String] = []
        if summary.compressed > 0 {
            parts.append(String(localized: "\(summary.compressed) compressed"))
        }
        if summary.alreadyOptimised > 0 {
            parts.append(String(localized: "\(summary.alreadyOptimised) already optimised"))
        }
        if summary.alreadyUnderTarget > 0 {
            parts.append(String(localized: "\(summary.alreadyUnderTarget) already under the target size"))
        }
        if summary.targetUnreachable > 0 {
            parts.append(String(localized: "\(summary.targetUnreachable) could not reach the target size"))
        }
        if summary.failed > 0 {
            parts.append(String(localized: "\(summary.failed) not processed"))
        }
        if summary.cancelled > 0 {
            parts.append(String(localized: "\(summary.cancelled) cancelled"))
        }
        // « a, b, c »: the narrow list pattern has no « and » in English, French and Dutch (CLDR: « {0}, {1} » for
        // every position), so the counts read the same in the three languages. The pattern follows the app language,
        // not the region, so that it always agrees with the translated counts.
        let counts = parts.formatted(.list(type: .and, width: .narrow).locale(Self.appLocale))
        guard summary.bytesSaved > 0 else { return counts }
        let saved = summary.bytesSaved.formatted(.byteCount(style: .file))
        return String(localized: "\(counts) — \(saved) saved")
    }

    private static func resultText(_ outcome: CompressionOutcome) -> String {
        switch outcome {
        case .compressed(let output, let before, let after, let report):
            let saving = before > 0 ? Double(after - before) / Double(before) : 0
            let beforeText = before.formatted(.byteCount(style: .file))
            let afterText = after.formatted(.byteCount(style: .file))
            let savingText = saving.formatted(.percent.precision(.fractionLength(0)))
            let outputName = output.lastPathComponent
            let result = String(localized: "\(beforeText) → \(afterText) (\(savingText)). Saved as “\(outputName)”.")
            guard report.repaired else { return result }
            let note = String(
                localized: "Note: the original file was damaged; Plume repaired it in the compressed copy.")
            return result + " " + note
        case .alreadyOptimised:
            return String(localized: "Already optimised; nothing was saved.")
        case .alreadyUnderTarget(_, let target):
            let targetText = ModeSettings.sizeText(bytes: target)
            return String(localized: "Already under \(targetText); nothing was saved.")
        case .targetUnreachable(_, let target, let smallest):
            let targetText = ModeSettings.sizeText(bytes: target)
            var smallestText = ModeSettings.sizeText(bytes: smallest)
            if smallestText == targetText {
                // « could not reach 10 MB …; the smallest … is 10 MB » would contradict itself: show the smallest size
                // in MB with two decimals, rounded up (it is always larger than the target).
                let megabytes = Measurement(value: Double(smallest) / 1_000_000, unit: UnitInformationStorage.megabytes)
                smallestText = megabytes.formatted(.measurement(
                    width: .abbreviated, usage: .asProvided,
                    numberFormatStyle: .number.precision(.fractionLength(2)).rounded(rule: .up)))
            }
            return String(localized: "Could not reach \(targetText) without too much quality loss; the smallest acceptable result is \(smallestText). Nothing was saved.")
        }
    }

    private static func reason(for error: PlumeError) -> String {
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

import Foundation

/// The target-size mode, « Fit under N MB » (product decision P6): the best quality whose result fits under a given
/// size. The engine runs with the steps of a fixed ladder, from the gentlest to the strongest; the search tries at most
/// `maxAttempts` of them, each a full compression into the pipeline's work folder, and publishes only the winner.
///
/// - The original already weighs at most the target: `.alreadyUnderTarget`, nothing is written.
/// - A step « fits » when its result weighs at most the target **and** saves at least
///   `CompressionPipeline.minimumSaving` (never larger, P5).
/// - A binary search finds the gentlest fitting step, assuming that stronger steps give smaller files. Since sizes
///   are not always monotone (a step may leave an image untouched that a stronger one re-encodes), the search then
///   probes once the nearest gentler step it has not tried (the step just above the winner has always been tried by
///   the search itself). On this 8-step ladder: at most 4 attempts in all (`attemptsOnThisLadder`; the cap of
///   `maxAttempts` = 5 is enforced as well).
/// - No step fits: nothing is saved. When some result saved at least `minimumSaving`, the outcome is
///   `.targetUnreachable` with the smallest of them (product decision P6: say how small Plume can go without too
///   much quality loss); otherwise the file is `.alreadyOptimised`.
///
/// The safety rules are the pipeline's: each attempt must open and keep the page count; the winner is moved next to
/// the original under the first free « (compressed) » name with an exclusive rename, never over an existing file.
public enum TargetSize {
    /// One rung of the ladder: the settings of one attempt.
    public struct Step: Hashable, Sendable, CustomStringConvertible {
        public let maxDPI: Double
        public let jpegQuality: Double

        public init(maxDPI: Double, jpegQuality: Double) {
            self.maxDPI = maxDPI
            self.jpegQuality = jpegQuality
        }

        public var settings: CompressionSettings {
            CompressionSettings(maxDPI: maxDPI, jpegQuality: jpegQuality)
        }

        /// « 144/0.70 »: dpi / JPEG quality (POSIX number format, for logs and the benchmark).
        public var description: String {
            String(format: "%.0f/%.2f", maxDPI, jpegQuality)
        }
    }

    /// The quality floor: the strongest step Plume accepts. Provisional (M1 plan, iteration 3): to be confirmed by a
    /// bench run (`plume-bench --target-ratios`), against Ghostscript /ebook's SSIM300 on the same files
    /// (design/engine-comparison.md, « Target size »).
    public static let floor = Step(maxDPI: 72, jpegQuality: 0.40)

    /// The steps, from the gentlest (High quality's values) to the strongest (`floor`). Screen (144/0.70) and E-mail
    /// (96/0.55) are rungs too.
    public static let ladder: [Step] = [
        Step(maxDPI: 200, jpegQuality: 0.82),
        Step(maxDPI: 170, jpegQuality: 0.76),
        Step(maxDPI: 144, jpegQuality: 0.70),
        Step(maxDPI: 120, jpegQuality: 0.62),
        Step(maxDPI: 96, jpegQuality: 0.55),
        Step(maxDPI: 96, jpegQuality: 0.45),
        Step(maxDPI: 84, jpegQuality: 0.42),
        floor,
    ]

    /// The most compressions one target-size run may make (a hard cap).
    public static let maxAttempts = 5

    /// The most compressions the search actually makes on `ladder` (8 steps: a binary search over 9 answers takes at
    /// most 4, and the probe only runs when the search took 3 or fewer). `testAttemptsBounded` checks it on every
    /// pattern; the progress bar is scaled on it so that it can reach 100 %.
    public static let attemptsOnThisLadder = 4

    /// Progress units per attempt: attempt k reports `done` from (k − 1) × `stepsPerAttempt` to k × `stepsPerAttempt`
    /// out of `attemptsOnThisLadder` × `stepsPerAttempt` (clamped to it), so `done` never goes back from one attempt
    /// to the next.
    public static let stepsPerAttempt = 100

    /// One compression of the search.
    public struct Attempt: Equatable, Sendable {
        /// The index of the step in `ladder`.
        public let step: Int
        /// The size of its result.
        public let bytes: Int64
        /// Whether the result fits: at most the target and at least `CompressionPipeline.minimumSaving` smaller.
        public let fits: Bool
    }

    /// What a target-size run did.
    public struct Search: Equatable, Sendable {
        public let outcome: CompressionOutcome
        /// Every compression, in order (empty when the original was already under the target).
        public let attempts: [Attempt]
        /// The index in `ladder` of the published result; nil when nothing was saved.
        public let chosenStep: Int?
    }

    /// Makes `input` fit under `target` bytes (see the type's comment). `progress` gets « attempt k » reports with a
    /// monotonic `done`.
    @concurrent
    public static func run(input: URL, target: Int64, engine: any PdfCompressionEngine,
                           label: OutputNaming.Label = .english,
                           progress: (@Sendable (CompressionProgress) -> Void)? = nil) async throws -> Search {
        try await run(input: input, target: target, engine: engine, label: label, progress: progress,
                      pageCounter: { CompressionPipeline.pageCount($0) })
    }

    /// Same as `run(input:target:engine:progress:)`, with the page counters of the safety check injected (tests).
    @concurrent
    static func run(input: URL, target: Int64, engine: any PdfCompressionEngine,
                    label: OutputNaming.Label = .english,
                    progress: (@Sendable (CompressionProgress) -> Void)? = nil,
                    pageCounter: @Sendable (URL) -> Int?,
                    originalPageCounter: @Sendable (URL) -> Int? = { CompressionPipeline.qpdfPageCount($0) })
        async throws -> Search {
        let before = try CompressionPipeline.fileSize(input)
        guard before > target else {
            return Search(outcome: .alreadyUnderTarget(before: before, target: target), attempts: [], chosenStep: nil)
        }

        let workFolder = try CompressionPipeline.makeWorkFolder(for: input)
        defer { try? FileManager.default.removeItem(at: workFolder) }

        let total = attemptsOnThisLadder * stepsPerAttempt
        var attempts: [Attempt] = []
        /// The gentlest fitting result so far, kept in the work folder until it is published or beaten.
        var winner: (step: Int, file: URL, report: CompressionReport, bytes: Int64)?
        // Binary search for the first fitting step: the answer lies in lower...upper (upper == ladder.count: none).
        var lower = 0
        var upper = ladder.count
        var probed = false

        while attempts.count < maxAttempts {
            let searching = lower < upper
            let step: Int
            if searching {
                step = (lower + upper) / 2
            } else if !probed, let found = winner?.step,
                      let gentler = (0..<found).reversed().first(where: { index in
                          !attempts.contains { $0.step == index }
                      }) {
                probed = true
                step = gentler
            } else {
                break
            }

            let number = attempts.count + 1
            let base = (number - 1) * stepsPerAttempt
            progress?(CompressionProgress(done: min(base, total), total: total, attempt: number))
            var engineProgress: (@Sendable (Int, Int) -> Void)?
            if let progress {
                engineProgress = { done, steps in
                    let part = steps > 0 ? min(max(done, 0), steps) * stepsPerAttempt / steps : 0
                    progress(CompressionProgress(done: min(base + part, total), total: total, attempt: number))
                }
            }

            let output = workFolder.appendingPathComponent("attempt-\(number).pdf", isDirectory: false)
            let (report, bytes) = try await CompressionPipeline.checkedCompress(
                input: input, output: output, settings: ladder[step].settings, engine: engine,
                progress: engineProgress, pageCounter: pageCounter, originalPageCounter: originalPageCounter)
            let fits = bytes <= target && CompressionPipeline.savesEnough(bytes, before: before)
            attempts.append(Attempt(step: step, bytes: bytes, fits: fits))

            if fits {
                // Every fitting step found later is gentler than this one (the search narrows below it; the probe
                // only looks at gentler steps), so the latest fit is always the winner.
                if let previous = winner {
                    try? FileManager.default.removeItem(at: previous.file)
                }
                winner = (step, output, report, bytes)
            } else {
                try? FileManager.default.removeItem(at: output)
            }
            if searching {
                if fits {
                    upper = step
                } else {
                    lower = step + 1
                }
            }
        }

        guard let best = winner else {
            let smallest = attempts.map(\.bytes).min() ?? before
            let outcome: CompressionOutcome = CompressionPipeline.savesEnough(smallest, before: before)
                ? .targetUnreachable(before: before, target: target, smallestBytes: smallest)
                : .alreadyOptimised(before: before, bestAfter: smallest)
            return Search(outcome: outcome, attempts: attempts, chosenStep: nil)
        }

        try Task.checkCancellation()
        let published = try CompressionPipeline.publish(best.file, nextTo: input, label: label)
        return Search(outcome: .compressed(output: published, before: before, after: best.bytes,
                                           report: best.report),
                      attempts: attempts, chosenStep: best.step)
    }
}

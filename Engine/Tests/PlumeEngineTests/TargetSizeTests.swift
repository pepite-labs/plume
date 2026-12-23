import Foundation
import os
import PlumeMeasure
import Testing
@testable import PlumeEngine

/// The ladder steps an engine ran, in order.
actor StepLog {
    private(set) var steps: [Int] = []
    func append(_ step: Int) { steps.append(step) }
}

/// An engine whose output size follows a fake curve: `sizes[step]` bytes for the ladder step it is given (not a real
/// PDF: the tests inject the page counter). It records the steps it ran and reports progress (0, 2), (1, 2), (2, 2).
struct CurveEngine: PdfCompressionEngine {
    let id = "curve"
    let sizes: [Int]
    var delay: Duration = .zero
    let log = StepLog()

    @concurrent
    func compress(input: URL, output: URL, settings: CompressionSettings,
                  progress: (@Sendable (Int, Int) -> Void)?) async throws -> CompressionReport {
        guard let step = TargetSize.ladder.firstIndex(where: { $0.settings == settings }),
              sizes.indices.contains(step) else {
            throw PlumeError.engine("not a ladder step: \(settings)")
        }
        await log.append(step)
        progress?(0, 2)
        if delay > .zero {
            try await Task.sleep(for: delay)
        }
        progress?(1, 2)
        try Data(repeating: 0x25, count: sizes[step]).write(to: output)
        progress?(2, 2)
        return CompressionReport(imagesRecoded: 1)
    }
}

/// Collects target-size progress reports from any thread.
final class ProgressRecorder: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [CompressionProgress]())

    func record(_ report: CompressionProgress) {
        lock.withLock { $0.append(report) }
    }

    var values: [CompressionProgress] { lock.withLock { $0 } }
}

/// The target-size search with stub engines (no corpus: these tests stay light). `Scratch` inputs weigh 10 000 bytes.
@Suite(.timeLimit(.minutes(1))) struct TargetSizeTests {
    static let onePage: @Sendable (URL) -> Int? = { _ in 1 }

    /// A curve where the steps in `fitting` give 4 000 − step bytes (under a 5 000-byte target, 60 % smaller) and the
    /// others `otherBytes` + step.
    static func curve(fitting: Set<Int>, otherBytes: Int = 6_000) -> [Int] {
        TargetSize.ladder.indices.map { fitting.contains($0) ? 4_000 - $0 : otherBytes + $0 }
    }

    @Test func ladderGoesFromGentlestToFloor() {
        #expect(TargetSize.ladder.count == 8)
        #expect(TargetSize.ladder.first == TargetSize.Step(maxDPI: 200, jpegQuality: 0.82))
        #expect(TargetSize.ladder.last == TargetSize.floor)
        #expect(TargetSize.floor.description == "72/0.40")
        for (gentler, stronger) in zip(TargetSize.ladder, TargetSize.ladder.dropFirst()) {
            #expect(gentler.maxDPI >= stronger.maxDPI && gentler.jpegQuality > stronger.jpegQuality)
        }
        #expect(TargetSize.ladder.contains { $0.settings == Preset.screen.settings })
        #expect(TargetSize.ladder.contains { $0.settings == Preset.email.settings })
        #expect(TargetSize.ladder.contains { $0.settings == Preset.highQuality.settings })
    }

    @Test func testAlreadyUnderTarget() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let engine = CurveEngine(sizes: Self.curve(fitting: Set(0..<8)))
        for target: Int64 in [10_000, 50_000] {
            let search = try await TargetSize.run(input: scratch.input, target: target, engine: engine,
                                                  pageCounter: Self.onePage)
            #expect(search.outcome == .alreadyUnderTarget(before: 10_000, target: target))
            #expect(search.attempts.isEmpty && search.chosenStep == nil)
        }
        #expect(await engine.log.steps.isEmpty, "the engine never runs")
        #expect(try scratch.names() == ["in.pdf"])
        #expect(try scratch.originalUnchanged())
    }

    /// An existing « (compressed) » file is never replaced: the winner lands as « (compressed 2) ».
    @Test func testNeverOverwrites() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let taken = scratch.folder.appendingPathComponent("in (compressed).pdf")
        try Data("keep me".utf8).write(to: taken)
        let engine = CurveEngine(sizes: Self.curve(fitting: Set(3..<8)))
        let search = try await TargetSize.run(input: scratch.input, target: 5_000, engine: engine,
                                              pageCounter: Self.onePage)
        guard case let .compressed(output, before, after, _) = search.outcome else {
            Issue.record("expected .compressed, got \(search.outcome)")
            return
        }
        #expect(output.lastPathComponent == "in (compressed 2).pdf")
        #expect(before == 10_000 && after == 4_000 - 3)
        #expect(search.chosenStep == 3)
        #expect(try Data(contentsOf: output).count == 4_000 - 3)
        #expect(try Data(contentsOf: taken) == Data("keep me".utf8))
        #expect(try scratch.names() == ["in.pdf", "in (compressed).pdf", "in (compressed 2).pdf"],
                "only the winner is published")
        #expect(try scratch.originalUnchanged())
    }

    /// Every pattern of fitting steps (2⁸): at most `maxAttempts` compressions, the published step fits, a monotone
    /// curve gives its first fitting step, and nothing is saved when no step fits.
    @Test func testAttemptsBounded() async throws {
        for pattern in 0..<(1 << TargetSize.ladder.count) {
            let fitting = Set(TargetSize.ladder.indices.filter { pattern & (1 << $0) != 0 })
            let scratch = try Scratch()
            defer { scratch.cleanUp() }
            let engine = CurveEngine(sizes: Self.curve(fitting: fitting))
            let search = try await TargetSize.run(input: scratch.input, target: 5_000, engine: engine,
                                                  pageCounter: Self.onePage)
            let label = "fitting \(fitting.sorted())"
            let steps = await engine.log.steps
            #expect(steps.count <= TargetSize.maxAttempts, "\(label): \(steps)")
            #expect(steps.count <= TargetSize.attemptsOnThisLadder, "\(label): \(steps)")
            #expect(steps == search.attempts.map(\.step), "\(label)")
            #expect(Set(steps).count == steps.count, "\(label): a step is never tried twice: \(steps)")
            if let chosen = search.chosenStep {
                #expect(fitting.contains(chosen), "\(label)")
                #expect(try scratch.names() == ["in.pdf", "in (compressed).pdf"], "\(label)")
            } else {
                #expect(fitting.isDisjoint(with: steps), "\(label): a fitting attempt was not published")
                #expect(try scratch.names() == ["in.pdf"], "\(label)")
            }
            // Monotone curves: the fitting steps are the strongest ones.
            if let first = fitting.min(), fitting == Set(first..<TargetSize.ladder.count) {
                #expect(search.chosenStep == first, "\(label)")
            }
            if fitting.isEmpty {
                let smallest = Int64(steps.map { 6_000 + $0 }.min() ?? 0)
                #expect(search.outcome == .targetUnreachable(before: 10_000, target: 5_000, smallestBytes: smallest),
                        "\(label)")
                #expect(steps.contains(TargetSize.ladder.count - 1), "\(label): the floor was tried")
            }
        }
    }

    /// A non-monotone curve: step 1 fits, steps 2 and 3 do not, 4 and stronger do. The binary search alone settles on
    /// 4; the probe of the nearest gentler untried step finds 1.
    @Test func probeFindsAGentlerStepOnANonMonotoneCurve() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let engine = CurveEngine(sizes: Self.curve(fitting: [1, 4, 5, 6, 7]))
        let search = try await TargetSize.run(input: scratch.input, target: 5_000, engine: engine,
                                              pageCounter: Self.onePage)
        #expect(await engine.log.steps == [4, 2, 3, 1])
        #expect(search.chosenStep == 1)
        guard case let .compressed(output, _, after, _) = search.outcome else {
            Issue.record("expected .compressed, got \(search.outcome)")
            return
        }
        #expect(after == 4_000 - 1)
        #expect(try Data(contentsOf: output).count == 4_000 - 1)
        #expect(try scratch.names() == ["in.pdf", "in (compressed).pdf"])
    }

    /// Results under the target but less than 5 % smaller do not fit (P5); when no result saves 5 %, the file is
    /// already optimised rather than « unreachable ».
    @Test func neverLargerRuleApplies() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        // 9 600 bytes: under a 9 900-byte target, but only 4 % smaller than 10 000.
        let engine = CurveEngine(sizes: Array(repeating: 9_600, count: TargetSize.ladder.count))
        let search = try await TargetSize.run(input: scratch.input, target: 9_900, engine: engine,
                                              pageCounter: Self.onePage)
        #expect(search.outcome == .alreadyOptimised(before: 10_000, bestAfter: 9_600))
        #expect(search.attempts.allSatisfy { !$0.fits })
        #expect(try scratch.names() == ["in.pdf"])
    }

    /// « attempt k »: each attempt starts at (k − 1) × `stepsPerAttempt`, `done` never goes back, the total is fixed.
    @Test func progressReportsAttemptsWithMonotonicDone() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let recorder = ProgressRecorder()
        let search = try await TargetSize.run(input: scratch.input, target: 5_000,
                                              engine: CurveEngine(sizes: Self.curve(fitting: Set(3..<8))),
                                              progress: { recorder.record($0) }, pageCounter: Self.onePage)
        let reports = recorder.values
        let total = TargetSize.attemptsOnThisLadder * TargetSize.stepsPerAttempt
        #expect(reports.allSatisfy { $0.total == total })
        #expect(zip(reports, reports.dropFirst()).allSatisfy {
            $0.done <= $1.done && ($0.attempt ?? 0) <= ($1.attempt ?? 0)
        }, "\(reports)")
        let attempts = search.attempts.count
        #expect(Set(reports.compactMap(\.attempt)) == Set(1...attempts))
        for k in 1...attempts {
            let first = reports.first { $0.attempt == k }
            #expect(first?.done == (k - 1) * TargetSize.stepsPerAttempt, "attempt \(k)")
            #expect(reports.last { $0.attempt == k }?.done == k * TargetSize.stepsPerAttempt, "attempt \(k)")
        }
    }

    /// Cancelling during an attempt throws `CancellationError`, saves nothing and removes the work folder.
    @Test func cancelledSearchLeavesNothingBehind() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let engine = BlockingEngine()
        let input = scratch.input
        let task = Task {
            try await TargetSize.run(input: input, target: 5_000, engine: engine, pageCounter: Self.onePage)
        }
        for await _ in engine.blocker.starts { break }
        task.cancel()
        let result = await task.result
        guard case .failure(let error) = result, error is CancellationError else {
            Issue.record("expected CancellationError, got \(result)")
            return
        }
        #expect(try scratch.names() == ["in.pdf"])
        for output in await engine.recorder.outputs {
            let workFolder = output.deletingLastPathComponent().path(percentEncoded: false)
            #expect(!FileManager.default.fileExists(atPath: workFolder), "the work folder is removed")
        }
    }

    /// A target-size item goes through the queue: « attempt k » progress with monotonic `done`, then done; the
    /// summary counts the three target-size outcomes.
    @Test func queueRunsTargetSizeItems() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let under = scratch.folder.appendingPathComponent("under.pdf")
        let unreachable = scratch.folder.appendingPathComponent("unreachable.pdf")
        try scratch.original.write(to: under)
        try scratch.original.write(to: unreachable)
        let engine = CurveEngine(sizes: Self.curve(fitting: Set(3..<8)), delay: .milliseconds(20))
        let queue = CompressionQueue(runner: { input, mode, progress in
            guard case .targetSize(let bytes) = mode else { throw PlumeError.engine("expected a target size") }
            return try await TargetSize.run(input: input, target: bytes, engine: engine, progress: progress,
                                            pageCounter: { _ in 1 }).outcome
        })
        let fits = await queue.add(scratch.input, mode: .targetSize(bytes: 5_000))
        let alreadyUnder = await queue.add(under, mode: .targetSize(bytes: 20_000))
        let notReached = await queue.add(unreachable, mode: .targetSize(bytes: 100))
        let (events, summary) = await QueueTests.eventsUntilIdle(queue)

        #expect(summary == CompressionQueue.Summary(compressed: 1, alreadyUnderTarget: 1, targetUnreachable: 1,
                                                    bytesSaved: 10_000 - (4_000 - 3)))
        let states = QueueTests.states(of: fits, in: events)
        var progress: [(done: Int, attempt: Int?)] = []
        for state in states {
            if case .working(let done, _, let attempt) = state {
                progress.append((done, attempt))
            }
        }
        #expect(progress.contains { $0.attempt == 1 }, "« attempt 1 » reached the queue: \(states)")
        #expect(zip(progress, progress.dropFirst()).allSatisfy {
            $0.done <= $1.done && ($0.attempt ?? 0) <= ($1.attempt ?? 0)
        }, "\(states)")
        guard case .done(.compressed(let output, _, _, _))? = states.last else {
            Issue.record("expected .done(.compressed), got \(states)")
            return
        }
        #expect(output.lastPathComponent == "in (compressed).pdf")
        #expect(await queue.item(alreadyUnder)?.state
            == CompressionQueue.ItemState.done(.alreadyUnderTarget(before: 10_000, target: 20_000)))
        #expect(await queue.item(notReached)?.state == CompressionQueue.ItemState.done(
            .targetUnreachable(before: 10_000, target: 100, smallestBytes: 4_000 - 7)))
        #expect(try scratch.names() == ["in.pdf", "under.pdf", "unreachable.pdf", "in (compressed).pdf"])
    }
}

/// The target-size mode with the real engine on two corpus files. Every attempt is a full compression: keep these
/// few. Serialized, like CorpusTests.
@Suite(.serialized) struct TargetSizeCorpusTests {
    /// The lowest SSIM300 of page 1 accepted for phone-photos fitted under 5 % of its size. A local estimate (Pillow
    /// resampling and JPEG on a crop of the corpus photo, compared at 300 dpi) gives 0.93–0.96 for every ladder step,
    /// the floor included, and about half of the page is margin (SSIM 1 there); 0.80 leaves room for the differences
    /// between that estimate and ImageIO / Core Graphics while still catching a broken page (missing or shifted
    /// image, wrong colours).
    static let minimumSSIM300 = 0.80

    @Test func testFitsUnderTarget() async throws {
        guard let source = Corpus.file("phone-photos.pdf") else { return }
        let work = try WorkFolder()
        defer { work.remove() }
        let input = work.file("phone-photos.pdf")
        try FileManager.default.copyItem(at: source, to: input)
        let before = try CompressionPipeline.fileSize(input)
        let target = Int64(Double(before) * 0.05)

        let search = try await TargetSize.run(input: input, target: target, engine: QPDFImageEngine())
        let steps = search.attempts.map { "\(TargetSize.ladder[$0.step])=\($0.bytes)\($0.fits ? " fits" : "")" }
        print("phone-photos.pdf, target \(target) bytes: \(steps.joined(separator: ", "))")
        #expect(search.attempts.count <= TargetSize.maxAttempts)
        guard case let .compressed(output, _, after, _) = search.outcome else {
            Issue.record("expected .compressed, got \(search.outcome)")
            return
        }
        #expect(after <= target)
        #expect(try CompressionPipeline.fileSize(output) == after)
        #expect(PDFInspector.pageCount(output) == PDFInspector.pageCount(input))
        #expect(try work.names() == ["phone-photos.pdf", "phone-photos (compressed).pdf"])
        #expect(try Data(contentsOf: input) == Data(contentsOf: source), "original unchanged")
        let fidelity = try #require(PDFInspector.fidelity(original: input, output: output))
        print("phone-photos.pdf, target size: step \(search.chosenStep.map { "\(TargetSize.ladder[$0])" } ?? "-"), "
            + "SSIM300 \(fidelity.ssim)")
        #expect(fidelity.ssim >= Self.minimumSSIM300, "SSIM300 \(fidelity.ssim)")
    }

    @Test func testUnreachableReportsSmallest() async throws {
        guard let source = Corpus.file("scan-grey-300dpi.pdf") else { return }
        let work = try WorkFolder()
        defer { work.remove() }
        let input = work.file("scan-grey-300dpi.pdf")
        try FileManager.default.copyItem(at: source, to: input)
        let before = try CompressionPipeline.fileSize(input)
        let target = Int64(Double(before) * 0.001)

        let search = try await TargetSize.run(input: input, target: target, engine: QPDFImageEngine())
        #expect(search.attempts.count <= TargetSize.maxAttempts)
        #expect(search.attempts.contains { $0.step == TargetSize.ladder.count - 1 }, "the floor was tried")
        guard case let .targetUnreachable(reportedBefore, reportedTarget, smallest) = search.outcome else {
            Issue.record("expected .targetUnreachable, got \(search.outcome)")
            return
        }
        #expect(reportedBefore == before && reportedTarget == target)
        #expect(smallest == search.attempts.map(\.bytes).min())
        #expect(smallest > target && CompressionPipeline.savesEnough(smallest, before: before), "\(smallest)")
        #expect(try work.names() == ["scan-grey-300dpi.pdf"], "no file created")
        #expect(try Data(contentsOf: input) == Data(contentsOf: source), "original unchanged")
    }
}

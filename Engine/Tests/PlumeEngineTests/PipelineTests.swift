import Foundation
import os
import Testing
@testable import PlumeEngine

/// Records the temporary output URLs an engine was given, to check that the pipeline removes them.
actor OutputRecorder {
    private(set) var outputs: [URL] = []
    func record(_ url: URL) { outputs.append(url) }
}

/// An engine that writes `outputBytes` bytes (not a real PDF: the tests inject the page counter) or throws.
struct FakeEngine: PdfCompressionEngine {
    let id = "fake"
    let outputBytes: Int
    var failure: PlumeError?
    let recorder = OutputRecorder()

    @concurrent
    func compress(input: URL, output: URL, settings: CompressionSettings,
                  progress: (@Sendable (Int, Int) -> Void)?) async throws -> CompressionReport {
        await recorder.record(output)
        progress?(1, 1)
        if let failure { throw failure }
        try Data(repeating: 0x25, count: outputBytes).write(to: output)
        return CompressionReport(imagesRecoded: 1)
    }
}

/// Collects progress steps from any thread.
final class StepRecorder: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [[Int]]())

    func record(_ done: Int, _ total: Int) {
        lock.withLock { $0.append([done, total]) }
    }

    var values: [[Int]] { lock.withLock { $0 } }
}

/// A fresh folder with one 10 000-byte input file, removed by `cleanUp()`.
struct Scratch {
    let folder: URL
    let input: URL
    let original: Data

    init(name: String = "in.pdf") throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("plume-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        input = folder.appendingPathComponent(name)
        original = Data((0..<10_000).map { UInt8(truncatingIfNeeded: $0) })
        try original.write(to: input)
    }

    func names() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)))
    }

    func originalUnchanged() throws -> Bool {
        try Data(contentsOf: input) == original
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: folder)
    }
}

@Suite struct PipelineTests {
    static let onePage: @Sendable (URL) -> Int? = { _ in 1 }

    @Test func savesNextToTheOriginal() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let outcome = try await CompressionPipeline.run(input: scratch.input, settings: Preset.screen.settings,
                                                        engine: FakeEngine(outputBytes: 4_000),
                                                        pageCounter: Self.onePage)
        guard case let .compressed(output, before, after, report) = outcome else {
            Issue.record("expected .compressed, got \(outcome)")
            return
        }
        #expect(output.lastPathComponent == "in (compressed).pdf")
        #expect(before == 10_000)
        #expect(after == 4_000)
        #expect(report.imagesRecoded == 1)
        #expect(try Data(contentsOf: output).count == 4_000)
        #expect(try scratch.names() == ["in.pdf", "in (compressed).pdf"])
        #expect(try scratch.originalUnchanged())
    }

    @Test func neverLarger() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        for bytes in [9_800, 10_000, 12_000] {
            let outcome = try await CompressionPipeline.run(input: scratch.input, settings: Preset.screen.settings,
                                                            engine: FakeEngine(outputBytes: bytes),
                                                            pageCounter: Self.onePage)
            #expect(outcome == .alreadyOptimised(before: 10_000, bestAfter: Int64(bytes)))
        }
        #expect(try scratch.names() == ["in.pdf"])
        #expect(try scratch.originalUnchanged())
    }

    @Test func existingFileIsNeverReplaced() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let taken = scratch.folder.appendingPathComponent("in (compressed).pdf")
        try Data("keep me".utf8).write(to: taken)
        let outcome = try await CompressionPipeline.run(input: scratch.input, settings: Preset.screen.settings,
                                                        engine: FakeEngine(outputBytes: 1_000),
                                                        pageCounter: Self.onePage)
        guard case let .compressed(output, _, _, _) = outcome else {
            Issue.record("expected .compressed, got \(outcome)")
            return
        }
        #expect(output.lastPathComponent == "in (compressed 2).pdf")
        #expect(try Data(contentsOf: taken) == Data("keep me".utf8))
        #expect(try scratch.originalUnchanged())
    }

    /// The exclusive move itself refuses an existing destination (the race between choosing a name and moving).
    @Test func exclusiveMoveRefusesExistingDestination() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let source = scratch.folder.appendingPathComponent("source.pdf")
        try Data("new".utf8).write(to: source)
        let destination = scratch.folder.appendingPathComponent("taken.pdf")
        try Data("old".utf8).write(to: destination)
        #expect(CompressionPipeline.moveExclusive(from: source, to: destination) == EEXIST)
        #expect(try Data(contentsOf: destination) == Data("old".utf8))
        #expect(FileManager.default.fileExists(atPath: source.path(percentEncoded: false)))
    }

    @Test func engineErrorLeavesNothingBehind() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let engine = FakeEngine(outputBytes: 1_000, failure: .engine("boom"))
        await #expect(throws: PlumeError.engine("boom")) {
            _ = try await CompressionPipeline.run(input: scratch.input, settings: Preset.screen.settings,
                                                  engine: engine, pageCounter: Self.onePage)
        }
        #expect(try scratch.names() == ["in.pdf"])
        #expect(try scratch.originalUnchanged())
        let outputs = await engine.recorder.outputs
        #expect(outputs.count == 1)
        for output in outputs {
            // The temporary folder is removed on every path.
            #expect(!FileManager.default.fileExists(atPath: output.deletingLastPathComponent().path(percentEncoded: false)))
        }
    }

    /// Cancelling while the engine works (it has already written part of its output) throws `CancellationError`,
    /// saves nothing next to the original and removes the work folder.
    @Test(.timeLimit(.minutes(1)))
    func cancelledRunLeavesNothingBehind() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let engine = BlockingEngine()
        let input = scratch.input
        let task = Task {
            try await CompressionPipeline.run(input: input, settings: Preset.screen.settings, engine: engine,
                                              pageCounter: Self.onePage)
        }
        for await _ in engine.blocker.starts { break }
        task.cancel()
        let result = await task.result
        guard case .failure(let error) = result, error is CancellationError else {
            Issue.record("expected CancellationError, got \(result)")
            return
        }
        #expect(try scratch.names() == ["in.pdf"])
        #expect(try scratch.originalUnchanged())
        let outputs = await engine.recorder.outputs
        #expect(outputs.count == 1)
        for output in outputs {
            #expect(!FileManager.default.fileExists(atPath: output.path(percentEncoded: false)), "partial output")
            let workFolder = output.deletingLastPathComponent().path(percentEncoded: false)
            #expect(!FileManager.default.fileExists(atPath: workFolder), "the work folder is removed")
        }
    }

    /// Core Graphics cannot open the original (a damaged file qpdf repairs): qpdf's page count of the original is
    /// used instead, and the output still has to open and keep that count.
    @Test func originalPageCountFallsBackToQpdf() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let input = scratch.input
        let coreGraphics: @Sendable (URL) -> Int? = { $0 == input ? nil : 2 }
        let outcome = try await CompressionPipeline.run(input: input, settings: Preset.screen.settings,
                                                        engine: FakeEngine(outputBytes: 4_000),
                                                        pageCounter: coreGraphics, originalPageCounter: { _ in 2 })
        guard case .compressed = outcome else {
            Issue.record("expected .compressed, got \(outcome)")
            return
        }
        await #expect(throws: PlumeError.outputInvalid) {
            _ = try await CompressionPipeline.run(input: input, settings: Preset.screen.settings,
                                                  engine: FakeEngine(outputBytes: 4_000),
                                                  pageCounter: coreGraphics, originalPageCounter: { _ in 3 })
        }
        await #expect(throws: PlumeError.unreadable("the original could not be opened to check the result")) {
            _ = try await CompressionPipeline.run(input: input, settings: Preset.screen.settings,
                                                  engine: FakeEngine(outputBytes: 4_000),
                                                  pageCounter: coreGraphics, originalPageCounter: { _ in nil })
        }
    }

    @Test func pageCountChangeIsRejected() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let input = scratch.input
        let counter: @Sendable (URL) -> Int? = { $0 == input ? 3 : 2 }
        await #expect(throws: PlumeError.outputInvalid) {
            _ = try await CompressionPipeline.run(input: scratch.input, settings: Preset.screen.settings,
                                                  engine: FakeEngine(outputBytes: 1_000), pageCounter: counter)
        }
        #expect(try scratch.names() == ["in.pdf"])
    }

    /// The pipeline hands the progress callback to the engine.
    @Test func progressReachesTheCaller() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let steps = StepRecorder()
        _ = try await CompressionPipeline.run(input: scratch.input, settings: Preset.screen.settings,
                                              engine: FakeEngine(outputBytes: 4_000),
                                              progress: { done, total in steps.record(done, total) },
                                              pageCounter: Self.onePage)
        #expect(steps.values == [[1, 1]])
    }

    @Test func noExtensionInput() async throws {
        let scratch = try Scratch(name: "scan")
        defer { scratch.cleanUp() }
        let outcome = try await CompressionPipeline.run(input: scratch.input, settings: Preset.email.settings,
                                                        engine: FakeEngine(outputBytes: 2_000),
                                                        pageCounter: Self.onePage)
        guard case let .compressed(output, _, _, _) = outcome else {
            Issue.record("expected .compressed, got \(outcome)")
            return
        }
        #expect(output.lastPathComponent == "scan (compressed).pdf")
    }
}

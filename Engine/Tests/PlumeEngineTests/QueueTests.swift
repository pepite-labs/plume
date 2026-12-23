import Foundation
import os
import Testing
@testable import PlumeEngine

/// Blocks a task until `release()` or until the task is cancelled (then `wait()` throws `CancellationError`), and
/// signals each start on `starts`. One waiter at a time.
final class Blocker: Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<Void, any Error>?
        /// The waiting task was cancelled before its continuation was stored.
        var cancelPending = false
        var released = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let startSignal: AsyncStream<Void>.Continuation
    /// One element each time a blocked engine starts.
    let starts: AsyncStream<Void>

    init() {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        starts = stream
        startSignal = continuation
    }

    func signalStart() {
        startSignal.yield()
    }

    /// Lets every current and future `wait()` return.
    func release() {
        let continuation = self.state.withLock { state -> CheckedContinuation<Void, any Error>? in
            state.released = true
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume()
    }

    func wait() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let early = self.state.withLock { state -> Result<Void, any Error>? in
                    if state.cancelPending {
                        state.cancelPending = false
                        return .failure(CancellationError())
                    }
                    if state.released { return .success(()) }
                    state.continuation = continuation
                    return nil
                }
                if let early {
                    continuation.resume(with: early)
                }
            }
        } onCancel: {
            let continuation = self.state.withLock { state -> CheckedContinuation<Void, any Error>? in
                guard let continuation = state.continuation else {
                    state.cancelPending = true
                    return nil
                }
                state.continuation = nil
                return continuation
            }
            continuation?.resume(throwing: CancellationError())
        }
    }
}

/// An engine that writes a partial output, reports (0, 3), signals its start, then blocks until its task is cancelled
/// (or the blocker is released, then it fails: it never writes a complete file).
struct BlockingEngine: PdfCompressionEngine {
    let id = "blocking"
    let blocker = Blocker()
    let recorder = OutputRecorder()

    @concurrent
    func compress(input: URL, output: URL, settings: CompressionSettings,
                  progress: (@Sendable (Int, Int) -> Void)?) async throws -> CompressionReport {
        await recorder.record(output)
        try Data("%PDF-partial".utf8).write(to: output)
        progress?(0, 3)
        blocker.signalStart()
        try await blocker.wait()
        throw PlumeError.engine("released")
    }
}

/// What the stub runners did, in order.
actor RunLog {
    private(set) var entries: [String] = []
    func append(_ entry: String) { entries.append(entry) }
}

struct OddError: Error {}

/// The queue with stub runners and stub engines (no corpus: these tests stay light).
@Suite(.timeLimit(.minutes(1))) struct QueueTests {
    typealias Queue = CompressionQueue

    /// The events up to and including the next `.idle`, and its summary.
    static func eventsUntilIdle(_ queue: Queue) async -> (events: [Queue.QueueEvent], summary: Queue.Summary?) {
        var events: [Queue.QueueEvent] = []
        for await event in queue.events {
            events.append(event)
            if case .idle(let summary) = event { return (events, summary) }
        }
        return (events, nil)
    }

    /// The state changes of `id`, in order.
    static func states(of id: Queue.ItemID, in events: [Queue.QueueEvent]) -> [Queue.ItemState] {
        var states: [Queue.ItemState] = []
        for event in events {
            if case .changed(let changed, let state) = event, changed == id {
                states.append(state)
            }
        }
        return states
    }

    /// The position of the first event that satisfies `predicate`, or nil.
    static func position(in events: [Queue.QueueEvent], where predicate: (Queue.QueueEvent) -> Bool) -> Int? {
        events.firstIndex(where: predicate)
    }

    static func urls(_ names: [String]) -> [URL] {
        names.map { URL(fileURLWithPath: "/plume-queue-tests/\($0)", isDirectory: false) }
    }

    @Test func filesAreProcessedOneAfterTheOtherInOrder() async throws {
        let log = RunLog()
        let queue = Queue(runner: { input, _, progress in
            let name = input.lastPathComponent
            await log.append("start \(name)")
            progress(CompressionProgress(done: 1, total: 2))
            try await Task.sleep(for: .milliseconds(20))
            progress(CompressionProgress(done: 2, total: 2))
            await log.append("end \(name)")
            return .alreadyOptimised(before: 100, bestAfter: 99)
        })
        let ids = await queue.add(Self.urls(["a.pdf", "b.pdf", "c.pdf"]), mode: .preset(.screen))
        let (events, summary) = await Self.eventsUntilIdle(queue)

        #expect(ids.map(\.rawValue) == [0, 1, 2])
        #expect(await log.entries == ["start a.pdf", "end a.pdf", "start b.pdf", "end b.pdf", "start c.pdf",
                                      "end c.pdf"])
        #expect(summary == Queue.Summary(alreadyOptimised: 3))
        for id in ids {
            let states = Self.states(of: id, in: events)
            #expect(states.first == Queue.ItemState.working(done: 0, total: 0), "\(id): \(states)")
            let done = Queue.ItemState.done(.alreadyOptimised(before: 100, bestAfter: 99))
            #expect(states.last == done, "\(id): \(states)")
            for state in states.dropFirst().dropLast() {
                guard case .working = state else {
                    Issue.record("\(id): only progress between working and done: \(states)")
                    continue
                }
            }
        }
        // The next file starts only after the previous one is done.
        for (previous, next) in zip(ids, ids.dropFirst()) {
            let done = Self.position(in: events) {
                if case .changed(let id, .done) = $0 { return id == previous }
                return false
            }
            let started = Self.position(in: events) {
                if case .changed(let id, .working) = $0 { return id == next }
                return false
            }
            #expect(done != nil && started != nil && (done ?? 0) < (started ?? 0), "\(previous) → \(next)")
        }
        let items = await queue.allItems
        #expect(items.map(\.input.lastPathComponent) == ["a.pdf", "b.pdf", "c.pdf"])
        #expect(await queue.isRunning == false)
    }

    /// Cancel while the first file is being compressed by the real pipeline: the running file and the pending ones
    /// end cancelled, nothing is saved next to the originals, and the pipeline's work folder is gone.
    @Test func cancelAllStopsTheRunningFileAndThePendingOnes() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let second = scratch.folder.appendingPathComponent("two.pdf")
        let third = scratch.folder.appendingPathComponent("three.pdf")
        try scratch.original.write(to: second)
        try scratch.original.write(to: third)
        let engine = BlockingEngine()
        let queue = Queue(runner: { input, _, progress in
            try await CompressionPipeline.run(input: input, settings: Preset.screen.settings, engine: engine,
                                              progress: { progress(CompressionProgress(done: $0, total: $1)) },
                                              pageCounter: { _ in 1 })
        })
        let ids = await queue.add([scratch.input, second, third], mode: .preset(.screen))
        for await _ in engine.blocker.starts { break }

        let running = await queue.item(ids[0])?.state
        guard case .working? = running else {
            Issue.record("the first file should be working: \(String(describing: running))")
            engine.blocker.release()
            return
        }
        #expect(await queue.item(ids[1])?.state == Queue.ItemState.pending)
        await queue.cancelAll()
        let (events, summary) = await Self.eventsUntilIdle(queue)

        #expect(summary == Queue.Summary(cancelled: 3))
        #expect(await queue.summary == Queue.Summary(cancelled: 3))
        for id in ids {
            #expect(await queue.item(id)?.state == Queue.ItemState.cancelled, "\(id)")
            #expect(Self.states(of: id, in: events).last == Queue.ItemState.cancelled, "\(id)")
        }
        #expect(Self.states(of: ids[1], in: events) == [.cancelled], "a pending file never starts")
        #expect(try scratch.names() == ["in.pdf", "two.pdf", "three.pdf"])
        #expect(try scratch.originalUnchanged())
        let outputs = await engine.recorder.outputs
        #expect(outputs.count == 1, "only the first file reached the engine")
        for output in outputs {
            let workFolder = output.deletingLastPathComponent().path(percentEncoded: false)
            #expect(!FileManager.default.fileExists(atPath: workFolder), "the work folder is removed")
        }
    }

    /// A real refusal thrown after `cancelAll()` (the file was refused just as the cancel came) keeps its error.
    @Test func refusalAfterCancelAllKeepsItsError() async throws {
        let blocker = Blocker()
        let queue = Queue(runner: { _, _, _ in
            blocker.signalStart()
            try? await blocker.wait()
            throw PlumeError.signed
        })
        let id = await queue.add(Self.urls(["signed.pdf"])[0], mode: .preset(.screen))
        for await _ in blocker.starts { break }
        await queue.cancelAll()
        let (_, summary) = await Self.eventsUntilIdle(queue)
        #expect(summary == Queue.Summary(failed: 1))
        #expect(await queue.item(id)?.state == Queue.ItemState.failed(.signed))
    }

    /// Files added after a cancellation are processed normally.
    @Test func filesAddedAfterCancelAllAreProcessed() async throws {
        let queue = Queue(runner: { _, _, _ in .alreadyOptimised(before: 10, bestAfter: 10) })
        await queue.cancelAll()
        let id = await queue.add(Self.urls(["late.pdf"])[0], mode: .preset(.email))
        let (_, summary) = await Self.eventsUntilIdle(queue)
        #expect(summary == Queue.Summary(alreadyOptimised: 1))
        #expect(await queue.item(id)?.state == Queue.ItemState.done(.alreadyOptimised(before: 10, bestAfter: 10)))
    }

    @Test func summaryCountsEveryStateAndTheBytesSaved() async throws {
        let settings = CompressionSettings(maxDPI: 100, jpegQuality: 0.5)
        let log = RunLog()
        let queue = Queue(runner: { input, mode, _ in
            await log.append(mode == .custom(settings) ? "custom" : "other")
            let output = input.deletingLastPathComponent().appendingPathComponent("out.pdf")
            switch input.lastPathComponent {
            case "big.pdf":
                return .compressed(output: output, before: 1_000, after: 400, report: CompressionReport())
            case "photo.pdf":
                return .compressed(output: output, before: 500, after: 100, report: CompressionReport(repaired: true))
            case "small.pdf":
                return .alreadyOptimised(before: 500, bestAfter: 490)
            case "signed.pdf":
                throw PlumeError.signed
            default:
                throw OddError()
            }
        })
        let ids = await queue.add(Self.urls(["big.pdf", "small.pdf", "signed.pdf", "odd.pdf", "photo.pdf"]),
                                  mode: .custom(settings))
        let (_, summary) = await Self.eventsUntilIdle(queue)

        let expected = Queue.Summary(compressed: 2, alreadyOptimised: 1, failed: 2, bytesSaved: 1_000)
        #expect(summary == expected)
        #expect(await queue.summary == expected)
        #expect(expected.done == 3 && expected.total == 5)
        #expect(await log.entries == Array(repeating: "custom", count: 5))
        #expect(await queue.item(ids[2])?.state == Queue.ItemState.failed(.signed))
        guard case .failed(.engine)? = await queue.item(ids[3])?.state else {
            Issue.record("a non-Plume error becomes .engine")
            return
        }
        if case .done(.compressed(_, _, _, let report))? = await queue.item(ids[4])?.state {
            #expect(report.repaired)
        } else {
            Issue.record("photo.pdf should be compressed")
        }
    }
}

import Foundation

/// How one file of the queue is compressed. Iteration 3 of M1 adds the target-size mode (« Fit under N MB ») as a
/// new case; until then every mode resolves to `CompressionSettings`.
public enum CompressionMode: Hashable, Sendable {
    /// One of the quality presets (product decision P6).
    case preset(Preset)
    /// Explicit values (tests, the benchmark).
    case custom(CompressionSettings)
}

/// A queue of files compressed one after the other (never in parallel: the work is memory-heavy, and one file at a
/// time keeps progress and cancellation simple). The app adds files and observes `events`; each item goes
/// pending → working(progress) → done(outcome) | failed(error) | cancelled.
///
/// `cancelAll()` cancels the running file and every pending one. A cancelled file never leaves a partial output: the
/// engines check for cancellation between images and before writing, and `CompressionPipeline` removes its work folder
/// on every path and checks again before publishing the result.
public actor CompressionQueue {
    /// A queue item's identity: 0, 1, 2… in the order the files were added.
    public struct ItemID: Hashable, Comparable, Sendable, CustomStringConvertible {
        public let rawValue: Int

        public init(rawValue: Int) {
            self.rawValue = rawValue
        }

        public static func < (lhs: ItemID, rhs: ItemID) -> Bool { lhs.rawValue < rhs.rawValue }

        public var description: String { String(rawValue) }
    }

    public enum ItemState: Equatable, Sendable {
        /// Waiting for its turn.
        case pending
        /// Being compressed: steps done out of steps in all, as the engine reports them ((0, 0) before the first
        /// report; an engine without steps never reports).
        case working(done: Int, total: Int)
        /// Finished: compressed (a new file next to the original) or already optimised (nothing saved).
        case done(CompressionOutcome)
        /// Refused or failed; nothing was saved.
        case failed(PlumeError)
        /// Cancelled before it finished; nothing was saved.
        case cancelled

        /// True for the states an item never leaves.
        public var isFinal: Bool {
            switch self {
            case .pending, .working: false
            case .done, .failed, .cancelled: true
            }
        }
    }

    public struct Item: Equatable, Identifiable, Sendable {
        public let id: ItemID
        public let input: URL
        public let mode: CompressionMode
        public internal(set) var state: ItemState
    }

    /// The count of items per state and the bytes saved by the compressed ones.
    public struct Summary: Equatable, Sendable {
        public var pending: Int
        public var working: Int
        /// Done, with a new file saved.
        public var compressed: Int
        /// Done, nothing saved: the saving was too small.
        public var alreadyOptimised: Int
        public var failed: Int
        public var cancelled: Int
        /// The sum of (before − after) over the compressed items.
        public var bytesSaved: Int64

        public init(pending: Int = 0, working: Int = 0, compressed: Int = 0, alreadyOptimised: Int = 0,
                    failed: Int = 0, cancelled: Int = 0, bytesSaved: Int64 = 0) {
            self.pending = pending
            self.working = working
            self.compressed = compressed
            self.alreadyOptimised = alreadyOptimised
            self.failed = failed
            self.cancelled = cancelled
            self.bytesSaved = bytesSaved
        }

        /// Items done (compressed or already optimised).
        public var done: Int { compressed + alreadyOptimised }
        /// Every item of the queue.
        public var total: Int { pending + working + done + failed + cancelled }
    }

    public enum QueueEvent: Equatable, Sendable {
        /// A file was added (state `.pending`).
        case added(Item)
        /// An item changed state (progress included).
        case changed(ItemID, ItemState)
        /// The queue has no pending or working item left; sent each time it becomes idle.
        case idle(Summary)
    }

    /// Compresses one file: the pipeline with the queue's engine, or a stub in the tests. `progress` gets (steps done,
    /// steps in all) from the engine's own task.
    typealias Runner = @Sendable (_ input: URL, _ mode: CompressionMode,
                                  _ progress: @escaping @Sendable (Int, Int) -> Void) async throws -> CompressionOutcome

    /// The queue's events, in order. One consumer (the app's model); the stream ends when the queue is released.
    public nonisolated let events: AsyncStream<QueueEvent>
    private let continuation: AsyncStream<QueueEvent>.Continuation
    private let runner: Runner

    private var items: [Item] = []
    private var nextID = 0
    /// The loop that takes pending items one by one; nil while idle.
    private var worker: Task<Void, Never>?
    /// The file being compressed, and whether its cancellation was requested.
    private var current: (id: ItemID, task: Task<CompressionOutcome, any Error>, cancelRequested: Bool)?

    /// A queue that runs `CompressionPipeline` with `engine` (the product's safety rules, P5).
    public init(engine: any PdfCompressionEngine) {
        let (stream, continuation) = AsyncStream<QueueEvent>.makeStream()
        events = stream
        self.continuation = continuation
        runner = Self.pipelineRunner(engine: engine)
    }

    /// A queue with an injected runner (tests).
    init(runner: @escaping Runner) {
        let (stream, continuation) = AsyncStream<QueueEvent>.makeStream()
        events = stream
        self.continuation = continuation
        self.runner = runner
    }

    deinit {
        continuation.finish()
    }

    static func pipelineRunner(engine: any PdfCompressionEngine) -> Runner {
        { input, mode, progress in
            // Files from a drop or an Open panel may be security-scoped; a plain URL just returns false.
            let accessing = input.startAccessingSecurityScopedResource()
            defer {
                if accessing { input.stopAccessingSecurityScopedResource() }
            }
            let settings: CompressionSettings
            switch mode {
            case .preset(let preset): settings = preset.settings
            case .custom(let custom): settings = custom
            }
            return try await CompressionPipeline.run(input: input, settings: settings, engine: engine,
                                                     progress: progress)
        }
    }

    // MARK: Adding and cancelling

    /// Appends `input`, compressed with `mode` when its turn comes; also while the queue is running.
    @discardableResult
    public func add(_ input: URL, mode: CompressionMode) -> ItemID {
        let id = ItemID(rawValue: nextID)
        nextID += 1
        let item = Item(id: id, input: input, mode: mode, state: .pending)
        items.append(item)
        continuation.yield(.added(item))
        startIfNeeded()
        return id
    }

    /// Appends `inputs` in order, all with `mode`.
    @discardableResult
    public func add(_ inputs: [URL], mode: CompressionMode) -> [ItemID] {
        inputs.map { add($0, mode: mode) }
    }

    /// Cancels the file being compressed and marks every pending file as cancelled. The running file becomes
    /// `.cancelled` when its task ends (or `.done` if it had already finished: a complete result is kept, never a
    /// partial one). Files added afterwards are processed normally.
    public func cancelAll() {
        for index in items.indices {
            if case .pending = items[index].state {
                setState(at: index, .cancelled)
            }
        }
        if var running = current {
            running.cancelRequested = true
            current = running
            running.task.cancel()
        }
    }

    // MARK: Reading

    /// A snapshot of every item, in the order they were added.
    public var allItems: [Item] { items }

    public func item(_ id: ItemID) -> Item? {
        items.first { $0.id == id }
    }

    /// True while an item is pending or working.
    public var isRunning: Bool { worker != nil }

    public var summary: Summary {
        var summary = Summary()
        for item in items {
            switch item.state {
            case .pending: summary.pending += 1
            case .working: summary.working += 1
            case .done(.compressed(_, let before, let after, _)):
                summary.compressed += 1
                summary.bytesSaved += max(0, before - after)
            case .done(.alreadyOptimised): summary.alreadyOptimised += 1
            case .failed: summary.failed += 1
            case .cancelled: summary.cancelled += 1
            }
        }
        return summary
    }

    // MARK: Processing

    private func startIfNeeded() {
        guard worker == nil else { return }
        worker = Task { await self.drain() }
    }

    /// Takes the first pending item until none is left. Runs on the actor; the compression itself runs in its own
    /// task (the pipeline is `@concurrent`), so the actor stays free for `add`, `cancelAll` and progress reports.
    private func drain() async {
        while let index = items.firstIndex(where: { $0.state == .pending }) {
            let item = items[index]
            setState(at: index, .working(done: 0, total: 0))
            let id = item.id
            let progress: @Sendable (Int, Int) -> Void = { [weak self] done, total in
                guard let self else { return }
                Task { await self.reportProgress(id, done: done, total: total) }
            }
            let runner = self.runner
            let task = Task<CompressionOutcome, any Error> {
                try await runner(item.input, item.mode, progress)
            }
            current = (id, task, false)
            let result = await task.result
            let cancelRequested = current?.cancelRequested ?? false
            current = nil
            finish(id, result: result, cancelRequested: cancelRequested)
        }
        // No suspension between the last check and here: an item added meanwhile is never missed.
        worker = nil
        continuation.yield(.idle(summary))
    }

    private func finish(_ id: ItemID, result: Result<CompressionOutcome, any Error>, cancelRequested: Bool) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        switch result {
        case .success(let outcome):
            setState(at: index, .done(outcome))
        case .failure(let error):
            // After cancelAll(), a cancellation (or an unexpected error) is shown as cancelled; a real refusal thrown
            // just before the cancellation took effect keeps its error.
            if error is CancellationError || (cancelRequested && !(error is PlumeError)) {
                setState(at: index, .cancelled)
            } else if let plumeError = error as? PlumeError {
                setState(at: index, .failed(plumeError))
            } else {
                setState(at: index, .failed(.engine(String(describing: error))))
            }
        }
    }

    /// Progress reports arrive through unstructured tasks, possibly out of order or after the item finished: only a
    /// working item moves, and only forwards. So `done` must be monotonic for one item: iteration 3's target-size
    /// mode (« attempt k ») must report a value that never goes back (for example steps over all attempts), or its
    /// reports are dropped.
    private func reportProgress(_ id: ItemID, done: Int, total: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }),
              case .working(let doneSoFar, _) = items[index].state, done >= doneSoFar else { return }
        setState(at: index, .working(done: done, total: total))
    }

    private func setState(at index: Int, _ state: ItemState) {
        items[index].state = state
        continuation.yield(.changed(items[index].id, state))
    }
}

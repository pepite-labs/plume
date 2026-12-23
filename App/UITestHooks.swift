import Foundation
import PlumeEngine

#if DEBUG
/// Debug-only hooks for the UI tests, which cannot drive the open panel or drag a file into the window.
enum UITestHooks {
    private static var arguments: [String] { ProcessInfo.processInfo.arguments }

    /// `-PlumeUITestOpen <path>`, repeatable: add those files to the queue at launch, in order, with the last-used
    /// mode.
    static var filesToOpen: [URL] {
        let arguments = self.arguments
        var files: [URL] = []
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let next = arguments.index(after: index)
            if arguments[index] == "-PlumeUITestOpen", next < arguments.endIndex {
                files.append(URL(fileURLWithPath: arguments[next]))
                index = arguments.index(after: next)
            } else {
                index = next
            }
        }
        return files
    }

    /// `-PlumeUITestDelay <seconds>`: sleep that long before each compression (cancellable), so that a test can
    /// cancel while the first file is still running.
    static var delayBeforeEachFile: Duration? {
        guard let flag = arguments.firstIndex(of: "-PlumeUITestDelay"),
              arguments.index(after: flag) < arguments.endIndex,
              let seconds = Double(arguments[arguments.index(after: flag)]), seconds > 0 else { return nil }
        return .milliseconds(Int(seconds * 1000))
    }

    /// The engine for the app: `engine`, behind a sleep before each compression when `-PlumeUITestDelay` is given.
    static func engine(wrapping engine: any PdfCompressionEngine) -> any PdfCompressionEngine {
        guard let delay = delayBeforeEachFile else { return engine }
        return DelayedEngine(base: engine, delay: delay)
    }

    /// `-PlumeUITestRemoveOutputs YES`: before the files are queued, remove the « (compressed…) » copies an earlier
    /// test or attempt left next to them (`<name> (compressed*).pdf`, and the same with the app language's suffix,
    /// for example `<name> (compressé*).pdf`). The app does it, not the test runner, whose sandbox may not let it
    /// write in that folder.
    static func removeOutputsIfRequested(nextTo files: [URL]) {
        guard arguments.contains("-PlumeUITestRemoveOutputs") else { return }
        // « (compressed », and « (compressé » in French: the first suffix without its closing parenthesis.
        let stems = Set(["(compressed)", CompressionModel.outputLabel.suffix(1)].map { String($0.dropLast()) })
        let fileManager = FileManager.default
        for file in files {
            let folder = file.deletingLastPathComponent()
            let base = file.deletingPathExtension().lastPathComponent + " "
            let names = (try? fileManager.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
            for name in names where name.lowercased().hasSuffix(").pdf")
                && stems.contains(where: { name.hasPrefix(base + $0) }) {
                try? fileManager.removeItem(at: folder.appendingPathComponent(name, isDirectory: false))
            }
        }
    }

    /// `-PlumeUITestNoQuitConfirmation YES`: quit at once, also while files are waiting or being compressed (no
    /// « quit anyway? » alert), so that a test that ends early never leaves the app waiting for an answer.
    static var skipsQuitConfirmation: Bool {
        arguments.contains("-PlumeUITestNoQuitConfirmation")
    }

    /// `-PlumeUITestResetSettings YES`: forget the last-used mode, so that every test starts from the defaults
    /// (UserDefaults outlive the app between tests).
    static func resetSettingsIfRequested() {
        guard arguments.contains("-PlumeUITestResetSettings") else { return }
        for key in ModeSettings.allKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}

/// Wraps an engine with a sleep before each compression (`-PlumeUITestDelay`). Nonisolated: engines run off the
/// main actor. In target-size mode the engine runs once per attempt, so the sleep comes before each attempt.
nonisolated struct DelayedEngine: PdfCompressionEngine {
    let base: any PdfCompressionEngine
    let delay: Duration

    var id: String { base.id }

    @concurrent
    func compress(input: URL, output: URL, settings: CompressionSettings,
                  progress: (@Sendable (Int, Int) -> Void)?) async throws -> CompressionReport {
        try await Task.sleep(for: delay)
        return try await base.compress(input: input, output: output, settings: settings, progress: progress)
    }
}
#endif

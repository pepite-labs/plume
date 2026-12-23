import AppKit
import PlumeEngine

/// Owns the compression model, so that files can reach the queue from outside the main window: the Finder's
/// « Compress with Plume » entry (`ServiceProvider`), « Open With » and a drop on the Dock icon
/// (`application(_:open:)`), and the UI-test hook. Main actor, by the target's default isolation.
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Created in `applicationDidFinishLaunching`, together with the `ServiceProvider` that holds it (or earlier, on
    /// first use: a file given to `application(_:open:)` at launch, or the window's first body).
    private(set) lazy var model: CompressionModel = AppDelegate.makeModel()

    /// Kept here as well as in `NSApp.servicesProvider`, so that its lifetime never depends on AppKit's reference.
    private var serviceProvider: ServiceProvider?

    /// True while the « quit anyway? » alert is shown.
    private var isConfirmingQuit = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The Services entry (App/Info.plist, NSServices): the provider must be set before AppKit delivers the
        // request that launched the app, which it does once launching has finished.
        let provider = ServiceProvider(model: model)
        serviceProvider = provider
        NSApp.servicesProvider = provider
        NSUpdateDynamicServices()

        #if DEBUG
        let files = UITestHooks.filesToOpen
        if !files.isEmpty {
            UITestHooks.removeOutputsIfRequested(nextTo: files)
            model.add(files, mode: ModeSettings.stored())
        }
        #endif
    }

    /// « Open With ▸ Plume » in the Finder and PDFs dropped on the Dock icon (App/Info.plist, CFBundleDocumentTypes):
    /// the same path as the Services entry.
    func application(_ application: NSApplication, open urls: [URL]) {
        #if DEBUG
        // The UI-test hook already adds the files given with -PlumeUITestOpen: never add them twice.
        let hooked = Set(UITestHooks.filesToOpen.map(\.standardizedFileURL))
        let files = urls.filter { !hooked.contains($0.standardizedFileURL) }
        guard !files.isEmpty else { return }
        #else
        let files = urls
        #endif
        FileIntake.open(files, in: model)
    }

    /// Quitting while files are waiting or being compressed asks first: « Compression in progress — quit anyway? »
    /// (Cancel, the default, or Quit). Quit cancels the queue (nothing is saved for those files), waits a few seconds
    /// for it to stop, so that the running file can clean up, then quits. When the queue is idle, Plume quits at once.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.isRunning else { return .terminateNow }
        #if DEBUG
        // UI tests may end while the queue runs: never wait for an alert there.
        if UITestHooks.skipsQuitConfirmation { return .terminateNow }
        #endif
        if isConfirmingQuit { return .terminateCancel }   // the alert is already shown, and will answer
        isConfirmingQuit = true
        Task {
            let quit = await confirmQuit()
            if quit {
                model.cancelAll()
                await waitUntilIdle(timeout: .seconds(5))
            }
            isConfirmingQuit = false
            NSApp.reply(toApplicationShouldTerminate: quit)
        }
        return .terminateLater
    }

    /// Shows the quit alert, as a sheet on the main window when it is open; true when the user chose Quit.
    private func confirmQuit() async -> Bool {
        // ⌘Q may come while Plume is hidden or in the background (the Dock menu): show the alert in front.
        if NSApp.isHidden {
            NSApp.unhide(nil)
        }
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Compression in progress — quit anyway?")
        alert.informativeText = String(localized: """
            The file being compressed and the files waiting will be cancelled; nothing will be saved for them.
            """)
        alert.addButton(withTitle: String(localized: "Cancel"))   // the first button: the default (Return)
        let quitButton = alert.addButton(withTitle: String(localized: "Quit"))
        quitButton.hasDestructiveAction = true
        let response: NSApplication.ModalResponse
        if let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain && $0.attachedSheet == nil }) {
            response = await alert.beginSheetModal(for: window)
        } else {
            response = alert.runModal()
        }
        return response == .alertSecondButtonReturn
    }

    /// Returns once no file is waiting or being compressed, or after `timeout`.
    private func waitUntilIdle(timeout: Duration) async {
        let deadline = ContinuousClock.now + timeout
        while model.isRunning, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// The qpdf + ImageIO engine (product decision P4, confirmed by the M0 engine comparison).
    private static func makeModel() -> CompressionModel {
        #if DEBUG
        let engine = UITestHooks.engine(wrapping: QPDFImageEngine())
        #else
        let engine: any PdfCompressionEngine = QPDFImageEngine()
        #endif
        return CompressionModel(engine: engine)
    }
}

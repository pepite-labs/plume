import AppKit
import PlumeEngine

/// Owns the compression model, so that files can reach the queue from outside the main window (the UI-test hook
/// today; the Services entry and « Open With » come later). Main actor, by the target's default isolation.
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Created on first use, on the main actor (the window's first body, or a file given at launch).
    private(set) lazy var model: CompressionModel = AppDelegate.makeModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        let files = UITestHooks.filesToOpen
        if !files.isEmpty {
            UITestHooks.removeOutputsIfRequested(nextTo: files)
            model.add(files, mode: ModeSettings.stored())
        }
        #endif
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

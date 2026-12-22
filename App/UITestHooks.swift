import Foundation

#if DEBUG
/// Debug-only hooks for the UI tests, which cannot drive the open panel or drag a file into the window.
enum UITestHooks {
    /// `-PlumeUITestOpen <path>` on the command line: compress that file as soon as the window appears.
    static var fileToOpen: URL? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: "-PlumeUITestOpen"),
              arguments.index(after: flag) < arguments.endIndex else { return nil }
        return URL(fileURLWithPath: arguments[arguments.index(after: flag)])
    }
}
#endif

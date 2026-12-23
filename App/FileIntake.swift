import AppKit
import UniformTypeIdentifiers

/// Files that reach Plume from outside its window: the Finder's « Compress with Plume » entry (`ServiceProvider`),
/// « Open With ▸ Plume » and a drop on the Dock icon (`AppDelegate.application(_:open:)`). Each takes the same path:
/// keep the PDFs, add them to the queue with the last-used mode, bring the window to the front. Main actor, by the
/// target's default isolation.
enum FileIntake {
    /// Adds the PDFs among `urls` to `model`'s queue with the mode last chosen in the window (`ModeSettings.stored()`)
    /// and brings the window to the front. Returns how many files were added.
    @discardableResult
    static func open(_ urls: [URL], in model: CompressionModel) -> Int {
        let files = pdfs(in: urls)
        if !files.isEmpty {
            model.add(files, mode: ModeSettings.stored())
        }
        bringWindowToFront()
        return files.count
    }

    /// The file URLs of `urls` that are PDFs, in order: by their content type, else (a file that cannot be read now)
    /// by the « .pdf » extension. Folders and other files are left out.
    static func pdfs(in urls: [URL]) -> [URL] {
        urls.filter { url in
            guard url.isFileURL else { return false }
            if let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType {
                return type.conforms(to: .pdf)
            }
            return url.pathExtension.lowercased() == "pdf"
        }
    }

    /// Activates Plume and shows its window. The window always exists while Plume runs: a SwiftUI app whose only
    /// scene is a `Window` quits when that window closes, and the Finder launches it again for the next file.
    static func bringWindowToFront() {
        NSApp.activate()
        let windows = NSApp.windows
        let window = windows.first(where: { $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized) })
            ?? windows.first(where: { $0.canBecomeMain })
        guard let window else { return }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
    }
}

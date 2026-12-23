import AppKit

/// The Finder's « Compress with Plume » entry (product decision P11): the `NSServices` item of App/Info.plist sends
/// the selected PDFs here (`NSMessage` `compressFiles`). Registered in `AppDelegate.applicationDidFinishLaunching`.
///
/// Main actor, by the target's default isolation: AppKit delivers service requests on the main thread, and Swift 6
/// checks that at the `@objc` entry point.
final class ServiceProvider: NSObject {
    private let model: CompressionModel

    init(model: CompressionModel) {
        self.model = model
        super.init()
    }

    /// Selector `compressFiles:userData:error:`, the form AppKit calls for the `NSMessage` `compressFiles`. Reads the
    /// file URLs of the pasteboard, keeps the PDFs and adds them to the queue with the last-used mode.
    @objc(compressFiles:userData:error:)
    func compressFiles(_ pboard: NSPasteboard, userData: String?,
                       error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let objects = pboard.readObjects(forClasses: [NSURL.self],
                                         options: [.urlReadingFileURLsOnly: true]) ?? []
        let urls = objects.compactMap { $0 as? URL }
        // `NSSendFileTypes` limits the entry to PDFs, so nothing is left out in practice; the error string is only
        // logged by the system, so it is not translated.
        if FileIntake.open(urls, in: model) == 0 {
            error.pointee = "Plume received no PDF file." as NSString
        }
    }
}

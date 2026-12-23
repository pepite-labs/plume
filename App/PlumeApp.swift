import SwiftUI

@main
struct PlumeApp: App {
    /// Owns the compression model (`AppDelegate.model`).
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        #if DEBUG
        UITestHooks.resetSettingsIfRequested()
        #endif
    }

    var body: some Scene {
        Window("Plume", id: "main") {
            ContentView(model: appDelegate.model)
                .frame(minWidth: 600, minHeight: 440)
        }
        .defaultSize(width: 640, height: 580)
        .windowResizability(.contentMinSize)
    }
}

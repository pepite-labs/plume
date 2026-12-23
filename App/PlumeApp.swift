import SwiftUI

@main
struct PlumeApp: App {
    @State private var model = CompressionModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .frame(minWidth: 480, minHeight: 360)
        }
        .windowResizability(.contentMinSize)
    }
}

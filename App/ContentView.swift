import AppKit
import PlumeEngine
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var model: CompressionModel
    @State private var isTargeted = false
    @State private var isImporting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            DropZoneView(isTargeted: isTargeted) { chooseFile() }
                .dropDestination(for: URL.self) { urls, _ in
                    guard let url = urls.first(where: { $0.pathExtension.lowercased() == "pdf" }),
                          !model.isWorking else { return false }
                    Task { await model.compress(url) }
                    return true
                } isTargeted: { isTargeted = $0 }

            HStack(spacing: 12) {
                Button("Open…", action: chooseFile)
                    .keyboardShortcut("o")
                    .accessibilityIdentifier("openButton")
                    .disabled(model.isWorking)

                Picker("Quality", selection: $model.preset) {
                    ForEach(Preset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityIdentifier("presetPicker")
                .disabled(model.isWorking)
            }

            HStack(spacing: 8) {
                if model.isWorking {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text("Compressing…"))
                }
                if !model.statusText.isEmpty {
                    Text(model.statusText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(Text(verbatim: model.statusText))
                        .accessibilityIdentifier("resultLine")
                }
                Spacer(minLength: 0)
                if let saved = model.savedFile {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([saved])
                    }
                    .accessibilityIdentifier("showInFinderButton")
                }
            }
            .frame(minHeight: 24)
        }
        .padding(20)
        // The window content is one container with a name, so that it is not an unnamed group.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Compress a PDF"))
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.pdf]) { result in
            if case .success(let url) = result {
                Task { await model.compress(url) }
            }
        }
        .task {
            #if DEBUG
            if let url = UITestHooks.fileToOpen {
                await model.compress(url)
            }
            #endif
        }
    }
}

extension ContentView {
    /// Opens the file chooser (the Open… button and a click on the drop area).
    func chooseFile() {
        if !model.isWorking { isImporting = true }
    }
}

extension Preset {
    /// The name shown in the quality picker.
    var title: LocalizedStringResource {
        switch self {
        case .screen: "Screen"
        case .email: "E-mail"
        case .highQuality: "High quality"
        }
    }
}

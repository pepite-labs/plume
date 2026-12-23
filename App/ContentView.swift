import PlumeEngine
import SwiftUI
import UniformTypeIdentifiers

/// The main window: a drop area, the queue, the Open… button and the mode picker, and the summary or Cancel.
struct ContentView: View {
    var model: CompressionModel

    /// The last-used mode (UserDefaults, local only: product decision P8).
    @AppStorage(ModeSettings.choiceKey) private var choice: ModeChoice = .screen
    @AppStorage(ModeSettings.megabytesKey) private var targetMegabytes = ModeSettings.defaultMegabytes
    @AppStorage(ModeSettings.customKey) private var targetIsCustom = false

    @State private var isTargeted = false
    @State private var isImporting = false
    /// The text of the custom size field. Every edit is parsed into `targetMegabytes` at once, so that a size typed
    /// but not yet confirmed with Return already applies to a drop or Open….
    @State private var customText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DropZoneView(isTargeted: isTargeted, compact: !model.rows.isEmpty) { chooseFiles() }
                .frame(height: model.rows.isEmpty ? nil : 56)

            if !model.rows.isEmpty {
                QueueListView(model: model)
            }

            HStack(spacing: 12) {
                Button("Open…", action: chooseFiles)
                    .keyboardShortcut("o")
                    .accessibilityIdentifier("openButton")

                Picker("Compression", selection: $choice) {
                    ForEach(ModeChoice.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("modePicker")

                Spacer(minLength: 0)
            }

            if choice == .fitUnder {
                targetSizeControls
            }

            HStack(spacing: 12) {
                if let summary = model.summaryText {
                    Text(verbatim: summary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(Text(verbatim: summary))
                        .accessibilityIdentifier("summaryLine")
                }
                Spacer(minLength: 0)
                if model.isRunning {
                    Button("Cancel", role: .cancel) { model.cancelAll() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityHint(Text("Stops the file being compressed and the files waiting."))
                        .accessibilityIdentifier("cancelButton")
                }
            }
            .frame(minHeight: 28)
        }
        .padding(20)
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            let pdfs = urls.filter { $0.pathExtension.lowercased() == "pdf" }
            guard !pdfs.isEmpty else { return false }
            model.add(pdfs, mode: currentMode)
            return true
        } isTargeted: { isTargeted = $0 }
        // The window content is one container with a name, so that it is not an unnamed group.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Compress PDF files"))
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.pdf],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                model.add(urls, mode: currentMode)
            }
        }
        .onChange(of: targetMegabytes) { _, newValue in
            let clamped = ModeSettings.clamped(newValue)
            if clamped != newValue { targetMegabytes = clamped }
        }
        .onChange(of: customText) { _, newValue in
            // Digits only: the locale's grouping separators and stray characters are ignored; empty keeps the size.
            if let typed = Int(newValue.filter({ $0.isASCII && $0.isNumber }).prefix(6)) {
                targetMegabytes = ModeSettings.clamped(typed)
            }
        }
        .onAppear { showCustomSize() }
    }

    /// « Fit under » 10 / 20 / 25 MB, or a custom size from 1 to 2000 MB.
    private var targetSizeControls: some View {
        HStack(spacing: 8) {
            Text("Target size:")
                .accessibilityHidden(true)

            Menu {
                ForEach(ModeSettings.menuMegabytes, id: \.self) { megabytes in
                    Button(ModeSettings.sizeText(megabytes: megabytes)) {
                        targetMegabytes = megabytes
                        targetIsCustom = false
                    }
                }
                Divider()
                Button("Custom…") {
                    targetIsCustom = true
                    showCustomSize()
                }
            } label: {
                Text(verbatim: ModeSettings.sizeText(megabytes: targetMegabytes))
            }
            .fixedSize()
            .accessibilityLabel(Text("Target size"))
            .accessibilityValue(Text(verbatim: ModeSettings.sizeText(megabytes: targetMegabytes)))
            .accessibilityIdentifier("targetSizeMenu")

            if targetIsCustom {
                TextField("Size in megabytes", text: $customText)
                    .frame(width: 72)
                    .onSubmit { showCustomSize() }
                    .accessibilityIdentifier("customTargetField")
                Text(verbatim: ModeSettings.megabyteUnitText)
                    .accessibilityHidden(true)
            }

            Spacer(minLength: 0)
        }
    }

    /// The mode for files added now (each file keeps the mode it was added with).
    private var currentMode: CompressionMode {
        ModeSettings.mode(choice: choice, megabytes: targetMegabytes)
    }

    /// Shows the current size in the custom field (after Custom…, and Return: a typed 2500 becomes 2000).
    private func showCustomSize() {
        customText = targetMegabytes.formatted(.number.grouping(.never))
    }

    /// Opens the file chooser (the Open… button and a click on the drop area); files are added to the queue, also
    /// while it is running.
    private func chooseFiles() {
        isImporting = true
    }
}

import AppKit
import SwiftUI

/// The queue: one row per file, in the order the files were added.
struct QueueListView: View {
    var model: CompressionModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(model.rows) { row in
                    QueueRowView(row: row, status: model.statusText(for: row))
                    Divider()
                }
            }
            .padding(.horizontal, 12)
        }
        .accessibilityLabel(Text("Files"))
        .accessibilityIdentifier("queueList")
        .background(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.secondary.opacity(0.5), lineWidth: 1)
        )
    }
}

/// One file: its name, the progress while it is compressed (« Attempt k » in target-size mode), its result, and the
/// buttons to show or open the compressed copy.
struct QueueRowView: View {
    let row: CompressionModel.Row
    let status: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: row.fileName)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)

            if let progress = row.progress {
                Group {
                    if progress.total > 0 {
                        ProgressView(value: Double(min(progress.done, progress.total)),
                                     total: Double(progress.total))
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                    }
                }
                .accessibilityLabel(Text("Compressing…"))
            }

            Text(verbatim: status)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(Text(verbatim: status))
                .accessibilityIdentifier("rowStatus-\(row.index)")

            if let saved = row.savedFile {
                HStack(spacing: 8) {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([saved])
                    }
                    .accessibilityIdentifier("showInFinder-\(row.index)")

                    Button("Open") {
                        NSWorkspace.shared.open(saved)
                    }
                    .accessibilityHint(Text("Opens the compressed copy in its default app."))
                    .accessibilityIdentifier("openResult-\(row.index)")
                }
            }
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: row.fileName))
        .accessibilityIdentifier("row-\(row.index)")
    }
}

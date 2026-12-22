import SwiftUI

/// The large area that accepts a dropped PDF.
struct DropZoneView: View {
    var isTargeted: Bool

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "arrow.down.doc")
                .font(.system(size: 40))
                .accessibilityHidden(true)
            Text("Drop a PDF here")
                .font(.title3)
        }
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(isTargeted ? Color.accentColor : Color.secondary,
                              style: StrokeStyle(lineWidth: 2, dash: [6]))
        )
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("dropZone")
    }
}

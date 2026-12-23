import SwiftUI

/// The large area that accepts a dropped PDF. Clicking it opens the file chooser, like the Open… button.
/// For assistive technologies it is one button, labelled like the visible text.
struct DropZoneView: View {
    var isTargeted: Bool
    var action: () -> Void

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
        .onTapGesture(perform: action)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Drop a PDF here"))
        .accessibilityHint(Text("Or click to choose a PDF file."))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, action)
        .accessibilityIdentifier("dropZone")
    }
}

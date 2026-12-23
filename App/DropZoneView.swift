import SwiftUI

/// The area that invites a drop of PDF files (the whole window accepts the drop). Clicking it opens the file chooser,
/// like the Open… button. Large while the queue is empty, a slim strip above the queue afterwards. For assistive
/// technologies it is one button, labelled like the visible text.
struct DropZoneView: View {
    var isTargeted: Bool
    var compact: Bool
    var action: () -> Void

    var body: some View {
        Group {
            if compact {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.doc")
                        .font(.title2)
                        .accessibilityHidden(true)
                    Text("Drop PDF files here")
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "arrow.down.doc")
                        .font(.system(size: 40))
                        .accessibilityHidden(true)
                    Text("Drop PDF files here")
                        .font(.title3)
                }
            }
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
        .accessibilityLabel(Text("Drop PDF files here"))
        .accessibilityHint(Text("Or click to choose PDF files."))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, action)
        .accessibilityIdentifier("dropZone")
    }
}

import SwiftUI

/// A button that copies and shows it where one looks: for two seconds it is filled, with a checkmark and `copied`.
struct CopyButton: View {
    let title: LocalizedStringResource
    let copied: LocalizedStringResource
    /// Only the icon, where the thing to copy stands beside it.
    var iconOnly = false
    /// As high as small push buttons, to stand beside them.
    var small = false
    /// For what stands beside it: true as long as the button shows that it copied.
    @Binding var done: Bool
    let text: () -> String
    @State private var times = 0
    @State private var hovering = false
    /// Where it copies to; the trial of the button uses its own.
    static var pasteboard = NSPasteboard.general

    var body: some View {
        Button(action: copy) {
            if iconOnly {
                Image(systemName: done ? "checkmark" : "doc.on.doc").frame(width: 16, height: 16).contentShape(Rectangle())
            } else {
                ZStack { // as wide as the wider one: nothing beside it moves
                    Label { Text(title) } icon: { Image(systemName: "doc.on.doc") }.opacity(done ? 0 : 1)
                    Label { Text(copied) } icon: { Image(systemName: "checkmark") }.opacity(done ? 1 : 0)
                }
                .font(small ? .system(size: NSFont.smallSystemFontSize) : .body)
                .fontWeight(.medium)
                .padding(.horizontal, small ? 8 : 12)
                .frame(height: small ? 20 : 28)
                .foregroundStyle(done ? Color(nsColor: .ottoPaper) : .primary)
                .background(Color.primary.opacity(done ? 0.92 : hovering ? 0.16 : 0.09), in: shape)
                .contentShape(shape)
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovering = $0 }
        .accessibilityLabel(Text(done ? copied : title))
        .task(id: times) { // copied again, it starts over
            guard done else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { withAnimation(.snappy) { done = false } }
        }
    }

    private var shape: AnyShape { small ? AnyShape(.rect(cornerRadius: 6)) : AnyShape(Capsule()) }

    private func copy() {
        Self.pasteboard.clearContents()
        Self.pasteboard.setString(text(), forType: .string)
        withAnimation(.snappy(duration: 0.2)) { done = true }
        times += 1
        AccessibilityNotification.Announcement(String(localized: copied)).post()
    }
}

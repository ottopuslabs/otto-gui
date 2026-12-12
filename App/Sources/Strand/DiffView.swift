import StrandCore
import SwiftUI

/// Unified diff of one file: hunk headers, old/new line numbers, +/- coloring.
struct DiffView: View {
    let diff: FileDiff

    private enum Item { case header(String), line(DiffLine), note(String) }

    private var items: [Item] {
        var out = diff.hunks.flatMap { [Item.header($0.header)] + $0.lines.map(Item.line) }
        if diff.truncated { out.append(.note("Diff truncated: file has too many changed lines to show.")) }
        return out
    }

    var body: some View {
        if diff.binary {
            ContentUnavailableView("Binary file", systemImage: "doc.zipper")
        } else if diff.hunks.isEmpty {
            ContentUnavailableView("No textual changes", systemImage: "doc")
        } else {
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in row(item) }
                }
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private func row(_ item: Item) -> some View {
        switch item {
        case let .header(text):
            Text(text).foregroundStyle(.secondary).padding(.vertical, 4).padding(.leading, 96)
                .frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.5))
        case let .note(text):
            Text(text).foregroundStyle(.secondary).padding(8)
        case let .line(l):
            HStack(spacing: 0) {
                number(l.oldLine)
                number(l.newLine)
                Text(prefix(l.kind) + l.text).fixedSize().padding(.leading, 8)
                Spacer(minLength: 0)
            }
            .background(tint(l.kind))
        }
    }

    private func number(_ n: UInt32?) -> some View {
        Text(n.map(String.init) ?? "").foregroundStyle(.tertiary).frame(width: 44, alignment: .trailing)
    }

    private func prefix(_ k: LineKind) -> String {
        switch k { case .added: "+"; case .removed: "-"; case .context: " " }
    }

    private func tint(_ k: LineKind) -> Color {
        switch k { case .added: .green.opacity(0.15); case .removed: .red.opacity(0.15); case .context: .clear }
    }
}

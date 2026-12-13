import GraftCore
import SwiftUI

/// Unified diff of one file with per-hunk actions. Click +/- lines to act on just those lines.
struct DiffView: View {
    let diff: FileDiff
    let path: String
    /// The working-tree row being shown; nil for a commit's diff (read-only).
    let row: ChangeRow?
    let onHunk: (Hunk, [UInt32]?, HunkAction) -> Void

    /// Selected line indices per hunk index.
    @State private var selection: [Int: Set<UInt32>] = [:]

    private enum Item { case header(Int), line(Int, Int), note(String) }

    private var items: [Item] {
        var out: [Item] = []
        for (h, hunk) in diff.hunks.enumerated() {
            out.append(.header(h))
            out += hunk.lines.indices.map { .line(h, $0) }
        }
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
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in view(item) }
                }
                .font(.system(size: 12, design: .monospaced))
            }
            .onChange(of: diff) { selection = [:] }
        }
    }

    @ViewBuilder private func view(_ item: Item) -> some View {
        switch item {
        case let .header(h): header(h)
        case let .note(text): Text(text).foregroundStyle(.secondary).padding(8)
        case let .line(h, i): line(h, i)
        }
    }

    private func header(_ h: Int) -> some View {
        let hunk = diff.hunks[h]
        let picked = selection[h].flatMap { $0.isEmpty ? nil : Array($0).sorted() }
        let noun = picked == nil ? "Hunk" : "Lines"
        return HStack(spacing: 6) {
            if let row, row.kind == .modified {
                if row.staged {
                    Button("Unstage \(noun)") { onHunk(hunk, picked, .unstage) }
                } else {
                    Button("Stage \(noun)") { onHunk(hunk, picked, .stage) }
                    Button("Discard \(noun)") { onHunk(hunk, picked, .discard) }
                }
            }
            Text(hunk.header).foregroundStyle(.secondary)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .font(.system(size: 11))
        .padding(.vertical, 4)
        .padding(.leading, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5))
    }

    private func line(_ h: Int, _ i: Int) -> some View {
        let l = diff.hunks[h].lines[i]
        let selected = selection[h]?.contains(UInt32(i)) == true
        return HStack(spacing: 0) {
            number(l.oldLine)
            number(l.newLine)
            Text(prefix(l.kind) + l.text).fixedSize().padding(.leading, 8)
            Spacer(minLength: 0)
        }
        .background(selected ? Color.accentColor.opacity(0.35) : tint(l.kind))
        .contentShape(Rectangle())
        .onTapGesture {
            guard l.kind != .context, row?.kind == .modified else { return }
            selection[h, default: []].formSymmetricDifference([UInt32(i)])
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

import OttoCore
import SwiftUI

/// Sidebar rows for the stashes. Click shows what is in one; its context menu, or the buttons above
/// its files, bring it back or delete it.
struct StashList: View {
    let model: RepoModel
    let stashes: [StashRow]

    var body: some View {
        ForEach(stashes, id: \.id) { stash in
            let selected = model.history == .stash(stash.id)
            Button { model.history = .stash(stash.id) } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(stash.message).lineLimit(1)
                    Text([stash.branch, Date(timeIntervalSince1970: TimeInterval(stash.time)).formatted(.relative(presentation: .named))]
                        .filter { !$0.isEmpty }.joined(separator: ", "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
            }
            .buttonStyle(.plain)
            .listRowBackground(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(selected ? 0.16 : 0)).padding(.horizontal, 8))
            .help(stash.message)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .contextMenu { StashActions(model: model, id: stash.id) }
        }
    }
}

struct StashActions: View {
    let model: RepoModel
    let id: String

    var body: some View {
        Button("Pop") { model.perform { [id] in try $0.applyStash(id: id, pop: true) } then: { model.history = .uncommitted } }
            .help("Bring the changes back and remove the stash")
        Button("Apply") { model.perform { [id] in try $0.applyStash(id: id, pop: false) } then: { model.history = .uncommitted } }
            .help("Bring the changes back and keep the stash")
        Button("Delete", role: .destructive) { model.perform { [id] in try $0.dropStash(id: id) } }
            .help("Delete the stash (⌥⌘Z puts it back)")
    }
}

/// Above a stash's files: what it is, and what to do with it.
struct StashHeader: View {
    let model: RepoModel
    let stash: StashRow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(stash.message).font(.headline).textSelection(.enabled)
                Text(stash.branch.isEmpty
                     ? "Stashed \(Date(timeIntervalSince1970: TimeInterval(stash.time)).formatted(.relative(presentation: .named)))"
                     : "Stashed \(Date(timeIntervalSince1970: TimeInterval(stash.time)).formatted(.relative(presentation: .named))) on \(stash.branch)")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack { StashActions(model: model, id: stash.id) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

/// Asks for a name before setting changes aside.
struct StashSheet: View {
    let model: RepoModel
    /// Empty for everything.
    let paths: [String]
    @Environment(\.dismiss) private var dismiss
    @State private var message = ""

    /// "README.md and 2 more": what goes in, and the stash's name unless another is typed. git's own
    /// would be the last commit's subject, the same for every stash made on it.
    private var what: String {
        let files = paths.isEmpty ? Set(model.rows.map(\.path)).sorted() : paths
        guard let first = files.first else { return String(localized: "Nothing") }
        let name = URL(fileURLWithPath: first).lastPathComponent
        return files.count == 1 ? name : String(localized: "\(name) and \(files.count - 1) more")
    }

    var body: some View {
        Form {
            TextField("Message", text: $message, prompt: Text(what))
            Text(paths.isEmpty ? String(localized: "Sets all changes aside, staged and new files included. Find them under Stashes in the sidebar.")
                              : String(localized: "Sets \(what) aside. Find it under Stashes in the sidebar."))
                .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Stash") {
                    let name = message.trimmingCharacters(in: .whitespaces).isEmpty ? what : message
                    model.perform { [paths] in try $0.stash(message: name, paths: paths) }
                    dismiss()
                }
            }
        }
    }
}

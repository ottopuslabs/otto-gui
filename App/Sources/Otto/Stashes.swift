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
            let files = model.stashFiles[stash.id]
            Button { model.history = .stash(stash.id) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "tray").font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 16)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(stash.message).lineLimit(1)
                        TimelineView(.everyMinute) { _ in
                            // Where the row is too narrow the branch goes, then the counts, before either is cut to a few letters.
                            ViewThatFits(in: .horizontal) {
                                line(stash, files)
                                line(stash, files, width: 56)
                                line(stash, files, branch: false)
                                line(stash, nil, branch: false)
                            }
                        }
                        .font(.caption)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
            }
            .buttonStyle(.plain)
            .padding(.leading, -4) // the tray under the section's title
            // As on a branch in view. Two lines fill more of the row: 4 pt further out its round corners would be cut off.
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.12)).padding(.horizontal, -16).padding(.vertical, -4)
                }
            }
            .help(help(stash, files))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .contextMenu { StashActions(model: model, id: stash.id) }
            .task(id: stash.id) { await model.readStashFiles(stash.id) }
        }
    }

    /// Where and when it was made, and its lines. `width` is what a long branch name asks for instead of all of its own.
    private func line(_ stash: StashRow, _ files: [FileChange]?, branch: Bool = true, width: CGFloat? = nil) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 0) {
                if branch, !stash.branch.isEmpty {
                    Text(stash.branch).truncationMode(.middle).frame(idealWidth: width)
                    Text(verbatim: ", ")
                }
                Text(stash.age).layoutPriority(1)
            }
            .foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 0)
            if let files { LineCounts(files: files).fixedSize() }
        }
    }

    /// The whole message, the branch, and what is in it: the first few files, one per line.
    private func help(_ stash: StashRow, _ files: [FileChange]?) -> String {
        let title = [stash.message, stash.branch].filter { !$0.isEmpty }.joined(separator: "\n")
        guard let files, !files.isEmpty else { return title }
        let shown = files.count > 8 ? 7 : files.count
        let more = files.count > shown ? [String(localized: "and \(files.count - shown) more")] : []
        return ([title, ""] + files.prefix(shown).map(\.path) + more).joined(separator: "\n")
    }
}

extension StashRow {
    var date: Date { Date(timeIntervalSince1970: TimeInterval(time)) }
    /// "2 hours ago"
    var age: String { date.formatted(.relative(presentation: .named)) }
}

extension RepoModel {
    /// Brings a stash's changes back and shows them; with `pop` the stash is then removed.
    func applyStash(_ id: String, pop: Bool) {
        perform { try $0.applyStash(id: id, pop: pop) } then: { self.history = .uncommitted }
    }

    func dropStash(_ id: String) { perform { try $0.dropStash(id: id) } }

    /// Once per stash: like any commit, what is in it never changes.
    func readStashFiles(_ id: String) async {
        guard let repo, stashFiles[id] == nil else { return }
        let files = await Task.detached { try? repo.stashFiles(id: id) }.value
        if let files, isOpen(repo) { stashFiles[id] = files }
    }
}

struct StashActions: View {
    let model: RepoModel
    let id: String

    var body: some View {
        Button("Pop") { model.applyStash(id, pop: true) }
        Button("Apply") { model.applyStash(id, pop: false) }
        Divider()
        Button("Delete", role: .destructive) { model.dropStash(id) }
    }
}

/// Above a stash's files: what it is, how much is in it, and what to do with it.
struct StashHeader: View {
    let model: RepoModel
    let stash: StashRow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                Text(stash.message).font(.headline).lineLimit(4).textSelection(.enabled).help(stash.message)
                Flow(spacing: 6) {
                    if !stash.branch.isEmpty {
                        // In the colour the branch has in the history; grey when it isn't in it, or was deleted.
                        let tip = model.branches.first { !$0.remote && $0.name == stash.branch }?.id
                        let grey = NSColor.systemGray.withAlphaComponent(0.28)
                        RefBadge(name: stash.branch, colors: model.log.contains { $0.id == tip } ? model.chip(stash.branch, on: tip ?? "") : (grey, .ink(on: grey)))
                    }
                    TimelineView(.everyMinute) { _ in
                        Text("Stashed \(stash.age)").font(.callout).foregroundStyle(.secondary)
                            .help(stash.date.formatted(date: .complete, time: .standard))
                    }
                }
                if let files = model.stashFiles[stash.id], !files.isEmpty {
                    HStack(spacing: 6) {
                        Text("\(files.count) files changed")
                        LineCounts(files: files)
                    }
                    .font(.callout)
                }
            }
            HStack {
                Button { model.applyStash(stash.id, pop: true) } label: { Text("Pop").frame(maxHeight: .infinity) } // as tall as Apply
                    .buttonStyle(.ottoProminent)
                    .help("Bring the changes back and remove the stash")
                Button("Apply") { model.applyStash(stash.id, pop: false) }
                    .help("Bring the changes back and keep the stash")
                Spacer(minLength: 0)
                Button("Delete", systemImage: "trash", role: .destructive) { model.dropStash(stash.id) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Delete the stash (⌥⌘Z puts it back)")
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .task(id: stash.id) { await model.readStashFiles(stash.id) } // the sidebar may be closed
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

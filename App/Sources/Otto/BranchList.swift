import OttoCore
import SwiftUI

/// Sidebar: local branches, stashes, remote branches grouped by remote, tags. Click shows a branch's tip in the
/// history, double-click checks it out, and dragging one branch onto a local branch merges or rebases.
struct BranchList: View {
    let model: RepoModel
    /// Asks the parent to show the New Branch sheet starting at the given ref (nil = HEAD).
    let newBranch: (String?) -> Void
    @AppStorage("showRemotes") private var showRemotes = true
    @AppStorage("showTags") private var showTags = false
    @AppStorage("showStashes") private var showStashes = true
    @State private var collapsed: Set<String> = []
    @State private var dropTarget: String?
    @State private var drop: (source: String, target: String)?

    /// Sidebar filter from the toolbar search.
    private func shown(_ name: String) -> Bool {
        let q = model.query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || name.localizedCaseInsensitiveContains(q)
    }

    var body: some View {
        // New branches: the branch menu in the toolbar, a commit's or branch's context menu, ⇧⌘N.
        Section("Local") {
            ForEach(model.branches.filter { !$0.remote && shown($0.name) }, id: \.name) { row($0) }
        }
        let stashes = model.stashes.filter { shown($0.message) }
        if !stashes.isEmpty {
            Section("Stashes", isExpanded: $showStashes) { StashList(model: model, stashes: stashes) }
        }
        let remote = model.branches.filter { $0.remote && shown($0.name) }
        if !remote.isEmpty {
            Section("Remotes", isExpanded: $showRemotes) {
                let groups = Dictionary(grouping: remote) { $0.remoteName ?? "" }
                ForEach(groups.keys.sorted(), id: \.self) { name in
                    DisclosureGroup(isExpanded: Binding(get: { !collapsed.contains(name) },
                                                        set: { if $0 { collapsed.remove(name) } else { collapsed.insert(name) } })) {
                        ForEach(groups[name] ?? [], id: \.name) { row($0) }
                    } label: {
                        Text(name)
                    }
                }
            }
        }
        let tags = model.tags.filter { shown($0.name) }
        if !tags.isEmpty {
            Section("Tags", isExpanded: $showTags) {
                ForEach(tags, id: \.name) { tag in
                    Label { Text(tag.name) } icon: { RefGlyph(kind: .tag) }
                        .contentShape(Rectangle())
                        .onTapGesture { model.reveal(tag.id) }
                        .draggable(tag.name)
                        .contextMenu {
                            Button("New Branch from \(tag.name)…") { newBranch(tag.name) }
                            Button("Merge \(tag.name) into \(model.branch)") { model.perform { try $0.merge(branch: tag.name) } }
                        }
                }
            }
        }
    }

    private func row(_ b: BranchRow) -> some View {
        let shown = b.remote ? String(b.name.dropFirst((b.remoteName?.count ?? -1) + 1)) : b.name
        return HStack {
            Label {
                Text(shown).fontWeight(b.isHead ? .semibold : .regular)
            } icon: {
                RefGlyph(kind: b.isHead ? .head : (b.remote ? .remote : .local))
            }
            .help(b.isHead ? "\(b.name) (checked out)" : b.name)
            Spacer()
            if b.gone {
                Text("gone").font(.caption).foregroundStyle(.secondary).help("The upstream branch was deleted")
            } else if b.ahead + b.behind > 0 {
                Text([b.ahead > 0 ? "↑\(b.ahead)" : nil, b.behind > 0 ? "↓\(b.behind)" : nil].compactMap { $0 }.joined(separator: " "))
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 5)
                    .background(.quaternary, in: Capsule())
                    .help("Commits ahead of / behind \(b.upstream ?? "upstream")")
            }
        }
        .contentShape(Rectangle())
        .listRowBackground(dropTarget == b.name ? RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(0.25)) : nil)
        .simultaneousGesture(TapGesture(count: 2).onEnded { checkout(b) })
        .simultaneousGesture(TapGesture().onEnded { model.reveal(b.id) }) // show its tip in the history
        .draggable(b.name)
        .dropDestination(for: String.self) { names, _ in
            guard !b.remote, let source = names.first, source != b.name else { return false }
            drop = (source, b.name)
            return true
        } isTargeted: { inside in
            if !b.remote { dropTarget = inside ? b.name : (dropTarget == b.name ? nil : dropTarget) }
        }
        .confirmationDialog(dropTitle, isPresented: Binding(get: { drop?.target == b.name }, set: { if !$0 { drop = nil } })) {
            if let (source, target) = drop {
                Button("Merge \(source) into \(target)") { run(target) { try $0.merge(branch: source) } }
                Button("Rebase \(target) onto \(source)") { run(target) { try $0.rebase(onto: source) } }
            }
        } message: {
            Text(dropMessage)
        }
        .contextMenu {
            Button("Checkout") { checkout(b) }.disabled(b.isHead)
            Button("New Branch from \(b.name)…") { newBranch(b.name) }
            if !b.isHead {
                Divider()
                Button("Merge \(b.name) into \(model.branch)") { model.perform { try $0.merge(branch: b.name) } }
                Button("Rebase \(model.branch) onto \(b.name)") { model.perform { try $0.rebase(onto: b.name) } }
            }
            if !b.remote {
                Divider()
                Button("Rename…") { model.renaming = b }
                Button("Delete", role: .destructive) { delete(b, force: false) }
                    .disabled(b.isHead)
                Button("Force Delete (unmerged)", role: .destructive) { delete(b, force: true) }
                    .disabled(b.isHead)
            } else if let remote = b.remoteName {
                Divider()
                Button("Delete on \(remote)…", role: .destructive) { model.deleting = (b, false) }
                    .disabled(model.busy != nil)
            }
        }
    }

    /// Asks first when there is one on the remote to delete along with it.
    private func delete(_ b: BranchRow, force: Bool) {
        if model.published(b) != nil { model.deleting = (b, force) }
        else { model.perform { try $0.deleteBranch(name: b.name, force: force) } }
    }

    private var dropTitle: String { drop.map { "\($0.source) → \($0.target)" } ?? "" }

    private var dropMessage: String {
        guard let drop, drop.target != model.branch else { return "Both steps can be undone with ⌥⌘Z." }
        let dirty = model.rows.isEmpty ? "" : " You have uncommitted changes: git refuses to switch if they would be overwritten."
        return "Otto switches to \(drop.target) first.\(dirty) Each step can be undone with ⌥⌘Z."
    }

    /// Switches to `target` when it isn't checked out, then runs `work` (merge or rebase) there.
    private func run(_ target: String, _ work: @escaping @Sendable (RepoHandle) throws -> Void) {
        let needsSwitch = target != model.branch
        model.perform { repo in
            if needsSwitch { try repo.checkout(name: target, remote: false) }
            try work(repo)
        }
        drop = nil
    }

    private func checkout(_ b: BranchRow) {
        guard !b.isHead else { return }
        model.perform { try $0.checkout(name: b.name, remote: b.remote) }
    }
}

/// Toolbar: the current branch; its menu switches to another local branch or creates one.
struct BranchMenu: View {
    let model: RepoModel
    let newBranch: () -> Void

    var body: some View {
        Menu {
            Section("Switch to") {
                ForEach(model.branches.filter { !$0.remote }, id: \.name) { b in
                    Toggle(b.name, isOn: Binding(get: { b.isHead }, set: { _ in
                        if !b.isHead { model.perform { try $0.checkout(name: b.name, remote: false) } }
                    }))
                }
            }
            Button("New Branch…", action: newBranch)
        } label: {
            Label(model.branch.isEmpty ? "Branch" : model.branch, systemImage: "arrow.triangle.branch")
                .labelStyle(.titleAndIcon)
        }
        .help("Current branch")
    }
}

/// Name + "switch to it" for a new branch.
struct NewBranchSheet: View {
    let start: String?
    let create: (String, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var checkout = true

    var body: some View {
        Form {
            TextField("Name", text: $name, prompt: Text("feature/my-change"))
            Toggle("Switch to the new branch", isOn: $checkout)
            Text("Starts at \(start ?? "HEAD")").foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .frame(width: 380)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Create") {
                    create(name.trimmingCharacters(in: .whitespaces), checkout)
                    dismiss()
                }
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }
}

/// A new name for a local branch, and for the one on the remote if asked to.
struct RenameBranchSheet: View {
    let model: RepoModel
    let branch: BranchRow
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var remote = false

    init(model: RepoModel, branch: BranchRow) {
        (self.model, self.branch) = (model, branch)
        _name = State(initialValue: branch.name)
    }

    var body: some View {
        let new = name.trimmingCharacters(in: .whitespaces)
        Form {
            TextField("Name", text: $name)
            if let upstream = model.published(branch) {
                Toggle("Rename \(upstream.name) too", isOn: $remote)
                if remote {
                    Text("Pushes the new name, then deletes the old one for everybody who uses it. Open pull requests from it may be closed. ⌥⌘Z can't undo this.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 380)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Rename") {
                    let work: @Sendable (RepoHandle) throws -> Void = { [branch, remote] in
                        try $0.renameBranch(name: branch.name, newName: new, remote: remote)
                    }
                    if remote { model.sync("Renaming…", work) } else { model.perform(work) }
                    dismiss()
                }
                .disabled(new.isEmpty || new == branch.name || (remote && model.busy != nil))
            }
        }
    }
}

/// Before deleting anything on a remote: says what goes, and where.
struct DeleteBranchDialog: ViewModifier {
    let model: RepoModel

    private var title: String {
        guard let (b, _) = model.deleting else { return "" }
        guard let remote = b.remoteName else { return "Delete \(b.name)?" }
        return "Delete \(b.name.dropFirst(remote.count + 1)) on \(remote)?"
    }

    func body(content: Content) -> some View {
        content.confirmationDialog(title, isPresented: Binding(get: { model.deleting != nil }, set: { if !$0 { model.deleting = nil } })) {
            if let (b, force) = model.deleting {
                if let remote = b.remoteName {
                    Button("Delete on \(remote)", role: .destructive) {
                        model.sync("Deleting…") { try $0.deleteRemoteBranch(name: b.name) }
                    }
                } else if let upstream = model.published(b) {
                    Button("Delete \(b.name) Only", role: .destructive) {
                        model.perform { try $0.deleteBranch(name: b.name, force: force) }
                    }
                    Button("Delete \(b.name) and \(upstream.name)", role: .destructive) {
                        model.sync("Deleting…") { try $0.deleteBranchAndUpstream(name: b.name, force: force) }
                    }
                    .disabled(model.busy != nil)
                }
            }
        } message: {
            if let (b, _) = model.deleting {
                if let remote = b.remoteName {
                    Text("It is deleted for everybody who uses \(remote). ⌥⌘Z can't undo this.")
                } else if let upstream = model.published(b) {
                    Text("\(upstream.name) is deleted for everybody who uses \(upstream.remoteName ?? "it"). ⌥⌘Z brings back \(b.name), but not \(upstream.name).")
                }
            }
        }
    }
}

import GraftCore
import SwiftUI

/// Sidebar: local branches, remote branches grouped by remote, tags. Click shows a branch's tip in the
/// history, double-click checks it out, and dragging one branch onto a local branch merges or rebases.
struct BranchList: View {
    let model: RepoModel
    /// Asks the parent to show the New Branch sheet starting at the given ref (nil = HEAD).
    let newBranch: (String?) -> Void
    @AppStorage("showRemotes") private var showRemotes = true
    @AppStorage("showTags") private var showTags = false
    @State private var collapsed: Set<String> = []
    @State private var dropTarget: String?
    @State private var drop: (source: String, target: String)?

    /// Sidebar filter from the toolbar search.
    private func shown(_ name: String) -> Bool {
        let q = model.query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || name.localizedCaseInsensitiveContains(q)
    }

    var body: some View {
        Section {
            ForEach(model.branches.filter { !$0.remote && shown($0.name) }, id: \.name) { row($0) }
        } header: {
            HStack {
                Text("Local")
                Spacer()
                Button("New Branch", systemImage: "plus") { newBranch(nil) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("New Branch… (⇧⌘N)")
            }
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
                        Label(name, systemImage: "network")
                    }
                }
            }
        }
        let tags = model.tags.filter { shown($0.name) }
        if !tags.isEmpty {
            Section("Tags", isExpanded: $showTags) {
                ForEach(tags, id: \.name) { tag in
                    Label(tag.name, systemImage: "tag")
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
            Label(shown, systemImage: b.isHead ? "checkmark.circle.fill" : (b.remote ? "arrow.triangle.branch" : "arrow.triangle.branch"))
                .fontWeight(b.isHead ? .semibold : .regular)
                .help(b.name)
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
                Button("Delete", role: .destructive) { model.perform { try $0.deleteBranch(name: b.name, force: false) } }
                    .disabled(b.isHead)
                Button("Force Delete (unmerged)", role: .destructive) { model.perform { try $0.deleteBranch(name: b.name, force: true) } }
                    .disabled(b.isHead)
            }
        }
    }

    private var dropTitle: String { drop.map { "\($0.source) → \($0.target)" } ?? "" }

    private var dropMessage: String {
        guard let drop, drop.target != model.branch else { return "Both steps can be undone with ⌥⌘Z." }
        let dirty = model.rows.isEmpty ? "" : " You have uncommitted changes: git refuses to switch if they would be overwritten."
        return "Graft switches to \(drop.target) first.\(dirty) Each step can be undone with ⌥⌘Z."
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
                    Button {
                        model.perform { try $0.checkout(name: b.name, remote: false) }
                    } label: {
                        if b.isHead { Label(b.name, systemImage: "checkmark") } else { Text(b.name) }
                    }
                    .disabled(b.isHead)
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

/// Above the history: which refs it walks.
struct HistoryBar: View {
    @Bindable var model: RepoModel
    @AppStorage("autoHistory") private var autoHistory = true

    var body: some View {
        HStack {
            Picker("History", selection: $model.scope) {
                Text("All Branches").tag(LogScope.all)
                Text("Local").tag(LogScope.local)
                Text("Current").tag(LogScope.current)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .controlSize(.small)
            .help("All branches and remotes, local branches only, or what the current branch contains")
            Spacer()
            Toggle(isOn: $autoHistory) { Image(systemName: "arrow.up.and.down.text.horizontal") }
                .toggleStyle(.button)
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help(autoHistory ? "History shrinks while you read a diff or write a commit. Click to keep it at full height."
                                  : "Keep the history at full height. Click to let it shrink while you read a diff.")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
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

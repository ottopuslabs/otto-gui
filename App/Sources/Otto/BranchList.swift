import OttoCore
import SwiftUI

/// Sidebar: the worktrees when there are several, pinned branches and folders, Local, Remote (a folder per remote) and
/// Tags, names with "/" in folders, then stashes; and a field above to filter them all. Click shows a branch's history, double-click checks it out,
/// and dragging one branch onto a local branch merges or rebases.
struct BranchList: View {
    let model: RepoModel
    /// Asks the parent to show the New Branch sheet starting at the given ref (nil = HEAD).
    let newBranch: (String?) -> Void
    @AppStorage("showStashes") private var showStashes = true
    @State private var filter = ""
    @FocusState private var filtering: Bool
    @State private var closed: Set<String> = []
    /// Closed while filtering, which opens everything: forgotten with the next filter.
    @State private var closedInResults: Set<String> = []
    @State private var cache = Cache()
    @State private var dropTarget: String?
    @State private var drop: (source: String, target: String)?

    /// The tree for the last input: the view is drawn again for much else (a drag, a folder, a fetch).
    private final class Cache {
        private var last = (input: BranchTree.Input(), tree: BranchTree(.init()))

        func tree(_ input: BranchTree.Input) -> BranchTree {
            if input != last.input { last = (input, BranchTree(input)) }
            return last.tree
        }
    }

    /// The checked-out branch, to tell a checkout from opening another repository or reading this one.
    private struct Head: Equatable {
        let repo: String
        let loaded: Bool
        let name: String?
    }

    /// The field here only: the toolbar's search is for commits, and leaves the branches alone.
    private var filters: [String] { [filter.trimmingCharacters(in: .whitespaces)] }

    var body: some View {
        VStack(spacing: 0) {
            // Above the list, to stay in sight while it scrolls.
            if model.repo != nil { field }
            List {
                if model.repo != nil { sections }
            }
            .listStyle(.sidebar)
        }
        .onChange(of: model.path, initial: true) { _, path in
            (filter, closed) = ("", ClosedFolders.load(path))
        }
        .onChange(of: filters) { closedInResults = [] }
        .confirmationDialog(dropTitle, isPresented: Binding(get: { drop != nil }, set: { if !$0 { drop = nil } })) {
            if let (source, target) = drop {
                Button("Merge \(source) into \(target)") { run(target) { try $0.merge(branch: source) } }
                Button("Rebase \(target) onto \(source)") { run(target) { try $0.rebase(onto: source) } }
            }
        } message: {
            Text(dropMessage)
        }
        .onChange(of: Head(repo: model.path, loaded: !model.branches.isEmpty, name: model.branches.first(where: \.isHead)?.name)) { old, new in
            guard old.repo == new.repo, old.loaded, let name = new.name else { return }
            let hidden = closed.intersection(BranchTree.folders(of: name, pinned: model.pins))
            if !hidden.isEmpty { remember(closed.subtracting(hidden)) }
        }
    }

    private var field: some View {
        HStack(spacing: 6) {
            TextField("Filter Branches", text: $filter, prompt: Text("Filter Branches").foregroundStyle(.tertiary))
                .textFieldStyle(.plain)
                .focused($filtering)
                .onExitCommand { if filter.isEmpty { filtering = false } else { filter = "" } }
            if !filter.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") { filter = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Show all branches (Esc)")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(height: 28)
        .background(Capsule().fill(Color(nsColor: .ottoPaper)).strokeBorder(Color(nsColor: .separatorColor)))
        .help("Filter branches, stashes and tags by name (⌥⌘F)")
        .background { Button("") { filtering = true }.keyboardShortcut("f", modifiers: [.command, .option]).hidden() }
        .padding(.horizontal, 8)
        .padding(.bottom, 4)
    }

    @ViewBuilder private var sections: some View {
        let filters = filters
        let tree = cache.tree(.init(branches: model.branches, tags: model.tags, worktrees: model.worktrees, filters: filters, closed: closedNow, pinned: model.pins))
        let stashes = model.stashes.filter { BranchTree.matches($0.message, filters) }
        // New branches: the branch menu in the toolbar, a commit's or branch's context menu, ⇧⌘N.
        Section {
            RefRows(rows: tree.worktrees, toggle: toggle) { WorktreeItem(model: model, worktree: $0, label: $1) }
            RefRows(rows: tree.pinned, toggle: toggle, pin: folderPin, viewed: { ViewedRef($0) == model.viewed }, targeted: { !$0.remote && $0.name == dropTarget }) { row($0, $1) }
            RefRows(rows: tree.local, toggle: toggle, pin: folderPin, viewed: { ViewedRef($0) == model.viewed }, targeted: { $0.name == dropTarget }) { row($0, $1) }
            RefRows(rows: tree.remote, toggle: toggle, pin: folderPin, viewed: { ViewedRef($0) == model.viewed }) { row($0, $1) }
            RefRows(rows: tree.tags, toggle: toggle, viewed: { ViewedRef($0) == model.viewed }) { tag, label in
                Label { Text(label).truncationMode(.middle) } icon: { RefGlyph(kind: .tag) }
                    .help(tag.name)
                    .contentShape(Rectangle())
                    .onTapGesture { model.view(ViewedRef(tag), tip: tag.id) }
                    .draggable(tag.name)
                    .contextMenu {
                        Button("New Branch from \(tag.name)…") { newBranch(tag.name) }
                        Button("Merge \(tag.name) into \(model.branch)") { model.perform { try $0.merge(branch: tag.name) } }
                    }
            }
            if searching, tree.worktrees.isEmpty, tree.pinned.isEmpty, tree.local.isEmpty, tree.remote.isEmpty, tree.tags.isEmpty, stashes.isEmpty {
                Text("No branches match").foregroundStyle(.secondary)
            }
        }
        if !stashes.isEmpty {
            Section("Stashes", isExpanded: isOpen("Stashes", $showStashes)) {
                StashList(model: model, stashes: stashes)
            }
        }
    }

    private var searching: Bool { filters.contains { !$0.isEmpty } }

    /// Results are always in sight, until the user closes their folder.
    private var closedNow: Set<String> { searching ? closedInResults : closed }

    /// Whether the folder with this id is pinned, and what changes that; nil where folders can't be.
    private func folderPin(_ id: String) -> (pinned: Bool, toggle: () -> Void)? {
        Pins.key(folder: id).map { key in (model.pins.contains(key), { withAnimation { model.togglePin(key) } }) }
    }

    private func toggle(_ folder: String) {
        // Results stay in sight in the folders of an opened one.
        if searching { closedInResults.formSymmetricDifference([folder]) }
        else { remember(BranchTree.toggled(folder, in: .init(branches: model.branches, tags: model.tags, closed: closed, pinned: model.pins))) }
    }

    /// A section's own state, except that the field here opens it as it does a folder.
    private func isOpen(_ section: String, _ remembered: Binding<Bool>) -> Binding<Bool> {
        guard searching else { return remembered }
        return Binding(get: { !closedInResults.contains(section) },
                       set: { if $0 { closedInResults.remove(section) } else { closedInResults.insert(section) } })
    }

    private func remember(_ folders: Set<String>) {
        closed = folders
        ClosedFolders.save(folders, for: model.path)
    }

    private func row(_ b: BranchRow, _ label: String) -> some View {
        BranchItem(model: model, b: b, label: label, newBranch: newBranch, drop: { drop = ($0, b.name) }) { inside in
            dropTarget = inside ? b.name : (dropTarget == b.name ? nil : dropTarget)
        }
        .equatable()
    }

    private var dropTitle: String { drop.map { "\($0.source) → \($0.target)" } ?? "" }

    private var dropMessage: String {
        guard let drop, drop.target != model.branch else { return String(localized: "Both steps can be undone with ⌥⌘Z.") }
        return model.rows.isEmpty
            ? String(localized: "Otto switches to \(drop.target) first. Each step can be undone with ⌥⌘Z.")
            : String(localized: "Otto switches to \(drop.target) first. You have uncommitted changes: git refuses to switch if they would be overwritten. Each step can be undone with ⌥⌘Z.")
    }

    /// Switches to `target` when it isn't checked out, then runs `work` (merge or rebase) there.
    private func run(_ target: String, _ work: @escaping @Sendable (RepoHandle) throws -> Void) {
        let needsSwitch = target != model.branch
        if needsSwitch, let b = model.branches.first(where: { !$0.remote && $0.name == target }), model.holder(of: b) != nil {
            drop = nil
            return model.checkout(b) // says where it is
        }
        model.perform { repo in
            if needsSwitch { try repo.checkout(name: target, remote: false) }
            try work(repo)
        }
        drop = nil
    }
}

/// A branch's row in the sidebar.
private struct BranchItem: View, Equatable {
    let model: RepoModel
    let b: BranchRow
    let label: String
    let newBranch: (String?) -> Void
    /// Something was dropped on it: the name of a branch or tag.
    let drop: (String) -> Void
    /// Something is dragged over it, or no more.
    let targeted: (Bool) -> Void

    /// The closures do the same for the same branch. Without this, opening a folder makes every row in sight
    /// again, with its gestures and menu, on top of those that come in.
    nonisolated static func == (a: Self, b: Self) -> Bool { a.model === b.model && a.b == b.b && a.label == b.label }

    var body: some View {
        let holder = model.holder(of: b)
        return Group {
            if b.isHead {
                // The mark shrinks before the name does.
                ViewThatFits(in: .horizontal) { line { Text("Current") }; line { Image(systemName: "checkmark") } }
                    .accessibilityElement(children: .combine)
            } else {
                line { EmptyView() }
            }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture(count: 2).onEnded { model.checkout(b) })
        .simultaneousGesture(TapGesture().onEnded { model.view(ViewedRef(b), tip: b.id) }) // its history, without a checkout
        .draggable(b.name)
        .dropDestination(for: String.self) { names, _ in
            guard !b.remote, let source = names.first, source != b.name else { return false }
            drop(source)
            return true
        } isTargeted: { inside in
            if !b.remote { targeted(inside) }
        }
        .contextMenu {
            if let holder {
                Button("Go to Worktree \(holder.name)…") { model.checkout(b) }
            } else {
                Button("Checkout") { model.checkout(b) }.disabled(b.isHead)
            }
            Button("New Branch from \(b.name)…") { newBranch(b.name) }
            Button(model.pins.contains(Pins.key(b)) ? "Unpin" : "Pin") { withAnimation { model.togglePin(Pins.key(b)) } }
            if !b.isHead {
                Divider()
                Button("Merge \(b.name) into \(model.branch)") { model.perform { try $0.merge(branch: b.name) } }
                Button("Rebase \(model.branch) onto \(b.name)") { model.perform { try $0.rebase(onto: b.name) } }
            }
            if !b.remote {
                Divider()
                Button("Rename…") { model.renaming = b }
                Button("Delete", role: .destructive) { delete(force: false) }
                    .disabled(b.isHead)
                Button("Force Delete (unmerged)", role: .destructive) { delete(force: true) }
                    .disabled(b.isHead)
            } else if let remote = b.remoteName {
                Divider()
                Button("Delete on \(remote)…", role: .destructive) { model.deleting = (b, false) }
                    .disabled(model.busy != nil)
            }
        }
    }

    /// A branch's name and state. `mark` is on the checked-out one: a row with a grey background is only in
    /// view, this one is where commits go.
    private func line(@ViewBuilder mark: () -> some View) -> some View {
        HStack {
            Label {
                Text(label).fontWeight(b.isHead ? .semibold : .regular).lineLimit(1).truncationMode(.middle)
            } icon: {
                RefGlyph(kind: b.isHead ? .head : (b.remote ? .remote : .local))
            }
            .help(b.isHead ? String(localized: "\(b.name) (checked out)") : b.name)
            Spacer(minLength: 4)
            if model.switching == ViewedRef(b) {
                ProgressView().controlSize(.small)
            } else if b.isHead {
                mark().font(.caption.weight(.semibold)).fixedSize()
                    .foregroundStyle(Color(nsColor: .ottoOnAccent))
                    .padding(.horizontal, 6)
                    .background(Color.ottoAccent, in: Capsule())
            } else if let holder = model.holder(of: b) {
                Image(nsImage: WorktreeIcon.small)
                    .foregroundStyle(.secondary)
                    .help("Checked out in the worktree \(holder.name)")
                    .accessibilityLabel(Text("Checked out in the worktree \(holder.name)"))
            }
            if b.gone {
                Text("gone").font(.caption).foregroundStyle(.secondary).help("The upstream branch was deleted")
            } else if b.ahead + b.behind > 0 {
                Text([b.ahead > 0 ? "↑\(b.ahead)" : nil, b.behind > 0 ? "↓\(b.behind)" : nil].compactMap { $0 }.joined(separator: " "))
                    .font(.caption.monospacedDigit())
                    .fixedSize()
                    .padding(.horizontal, 5)
                    .background(.quaternary, in: Capsule())
                    .help(b.upstream.map { String(localized: "Commits ahead of / behind \($0)") } ?? String(localized: "Commits ahead of / behind upstream"))
            }
        }
    }

    /// Asks first when there is one on the remote to delete along with it.
    private func delete(force: Bool) {
        if model.published(b) != nil { model.deleting = (b, force) }
        else { model.perform { try $0.deleteBranch(name: b.name, force: force) } }
    }
}

/// Branches or tags and their folders. Rows of their own with an arrow drawn here, not DisclosureGroups:
/// the list loses track of which of those are open when a filter takes them away and brings them back.
private struct RefRows<Ref, Content: View>: View {
    let rows: [RefRow<Ref>]
    /// Opens or closes the folder with the given id.
    let toggle: (String) -> Void
    /// A folder's pin, for its context menu.
    var pin: (String) -> (pinned: Bool, toggle: () -> Void)? = { _ in nil }
    /// Whether the history shows a ref's commits.
    var viewed: (Ref) -> Bool = { _ in false }
    /// Whether something is being dragged onto a ref.
    var targeted: (Ref) -> Bool = { _ in false }
    /// The row of a ref, under the given label.
    @ViewBuilder let content: (Ref, String) -> Content

    var body: some View {
        ForEach(rows) { row in
            HStack(spacing: 0) {
                if let ref = row.ref { content(ref, row.label).labelStyle(Tight()) } else { folder(row) }
            }
            // One step per level, the arrow's width: a ref's dot sits under the first letter of its folder's
            // name (the dot is drawn 4 pt into its mark's frame).
            .padding(.leading, Self.step * CGFloat(row.depth) - (row.ref == nil ? 0 : 4))
            // All of the row. With listRowBackground here the list looks at every row, not just those in sight.
            .background {
                if let ref = row.ref, targeted(ref) || viewed(ref) {
                    RoundedRectangle(cornerRadius: 5).fill(targeted(ref) ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.12)).padding(.horizontal, -16).padding(.vertical, -8)
                }
            }
        }
    }

    static var step: CGFloat { 12 }

    /// Name close to its mark: the list's own Label leaves an icon column wide enough to push it ~14 pt further.
    private struct Tight: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 4) { configuration.icon; configuration.title }
        }
    }

    private func folder(_ row: RefRow<Ref>) -> some View {
        Button { withAnimation { toggle(row.id) } } label: {
            HStack(spacing: 0) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .rotationEffect(.degrees(row.open ? 90 : 0))
                    .frame(width: Self.step, alignment: .leading)
                // Closed, it stands in for what is inside.
                Text(row.label).fontWeight(row.hasHead && !row.open ? .semibold : .regular)
                Spacer()
                if !row.open || row.depth == 0 { // a top node always: how many there are
                    Text("\(row.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(row.open ? Text("Expanded") : Text("Collapsed"))
        .contextMenu {
            if let pin = self.pin(row.id) { Button(pin.pinned ? "Unpin" : "Pin", action: pin.toggle) }
        }
    }
}

/// Toolbar: the current branch; its menu switches to another local branch or creates one.
struct BranchMenu: View, Equatable {
    let model: RepoModel
    let newBranch: () -> Void

    /// Drawn again when what it reads from the model changes, not with the toolbar around it: the menu has an
    /// item for every branch, and they are all made each time.
    nonisolated static func == (a: Self, b: Self) -> Bool { a.model === b.model }

    var body: some View {
        Menu {
            Section("Switch to") {
                ForEach(model.branches.filter { !$0.remote }, id: \.name) { b in
                    Toggle(b.name, isOn: Binding(get: { b.isHead }, set: { _ in
                        model.checkout(b)
                    }))
                }
            }
            Button("New Branch…", action: newBranch)
        } label: {
            Label(model.branch.isEmpty ? String(localized: "Branch") : model.branch.middleTruncated(), systemImage: "arrow.triangle.branch")
        }
        .labelStyle(.titleAndIcon) // on the menu: inside its label the toolbar ignores it and shows the icon only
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
                    // The pins go along, once it worked.
                    let (repo, upstream) = (model.path, remote ? model.published(branch) : nil)
                    let renamed: @MainActor () -> Void = { [model, branch] in
                        model.copyPin(of: branch, to: new, in: repo)
                        if let upstream, let name = upstream.remoteName { model.copyPin(of: upstream, to: "\(name)/\(new)", in: repo) }
                    }
                    if remote { model.sync("Renaming…", done: "Renamed", work, then: renamed) } else { model.perform(work, then: renamed) }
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
        guard let remote = b.remoteName else { return String(localized: "Delete \(b.name)?") }
        return String(localized: "Delete \(String(b.name.dropFirst(remote.count + 1))) on \(remote)?")
    }

    func body(content: Content) -> some View {
        content.confirmationDialog(title, isPresented: Binding(get: { model.deleting != nil }, set: { if !$0 { model.deleting = nil } })) {
            if let (b, force) = model.deleting {
                if let remote = b.remoteName {
                    Button("Delete on \(remote)", role: .destructive) {
                        model.sync("Deleting…", done: "Deleted") { try $0.deleteRemoteBranch(name: b.name) }
                    }
                } else if let upstream = model.published(b) {
                    Button("Delete \(b.name) Only", role: .destructive) {
                        model.perform { try $0.deleteBranch(name: b.name, force: force) }
                    }
                    Button("Delete \(b.name) and \(upstream.name)", role: .destructive) {
                        model.sync("Deleting…", done: "Deleted") { try $0.deleteBranchAndUpstream(name: b.name, force: force) }
                    }
                    .disabled(model.busy != nil)
                }
            }
        } message: {
            if let (b, _) = model.deleting {
                if let remote = b.remoteName {
                    Text("It is deleted for everybody who uses \(remote). ⌥⌘Z can't undo this.")
                } else if let upstream = model.published(b) {
                    Text("\(upstream.name) is deleted for everybody who uses \(upstream.remoteName ?? String(localized: "the remote")). ⌥⌘Z brings back \(b.name), but not \(upstream.name).")
                }
            }
        }
    }
}

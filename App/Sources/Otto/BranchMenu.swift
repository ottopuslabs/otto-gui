import OttoCore
import SwiftUI

/// Toolbar: the current branch. Opens a list of the branches to search and switch to.
struct BranchMenu: View, Equatable {
    let model: RepoModel
    let newBranch: () -> Void
    @State private var dropdown = Dropdown()

    /// Drawn again when what it reads from the model changes, not with the toolbar around it. The branches are
    /// read only by the open list: closed, it costs the same with ten as with thousands.
    nonisolated static func == (a: Self, b: Self) -> Bool { a.model === b.model }

    var body: some View {
        Button {
            dropdown.toggle { BranchSwitcher(model: model, newBranch: newBranch) { dropdown.close() } }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.triangle.branch")
                Text(model.branch.isEmpty ? String(localized: "Branch") : model.branch.middleTruncated())
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold)).foregroundStyle(Color(nsColor: .secondaryLabelColor))
            }
            .softMenuIcon()
        }
        .help("Current branch")
        .background { DropdownAnchor(dropdown: dropdown) }
    }
}

/// The branches as in the sidebar, pinned, Local and Remote, in folders that open and close, under a search
/// field that has the keyboard: ↑ and ↓ move, Return switches, → and ← open and close a folder.
private struct BranchSwitcher: View {
    let model: RepoModel
    let newBranch: () -> Void
    let close: () -> Void
    @State private var filter = ""
    @FocusState private var typing: Bool
    @State private var closed: Set<String> = []
    /// Closed while searching, which opens everything: forgotten with the next search.
    @State private var closedInResults: Set<String> = []
    /// The row Return acts on.
    @State private var chosen: String?
    @State private var hovered: String?
    @State private var cache = BranchTreeCache()
    @State private var unsearched = BranchTreeCache()

    private static let rowHeight: CGFloat = 28

    /// The hovered row's id for New Branch…, which no branch has.
    private static let new = "//"

    private var query: String { filter.trimmingCharacters(in: .whitespaces) }
    private var searching: Bool { !query.isEmpty }

    private var rows: [RefRow<BranchRow>] {
        cache.tree(.init(branches: model.branches, filters: [query], closed: searching ? closedInResults : closed, pinned: model.pins)).switchable
    }

    /// As many rows as there are without a search, so that the list doesn't jump while typing.
    private var height: CGFloat {
        let rows = unsearched.tree(.init(branches: model.branches, closed: closed, pinned: model.pins)).switchable
        return min(max(CGFloat(rows.count) * Self.rowHeight + 8, 120), 400)
    }

    var body: some View {
        let rows = rows
        ScrollViewReader { scroll in
            VStack(spacing: 0) {
                field(scroll)
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { line($0) }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
                .overlay { if rows.isEmpty, searching { Text("No branches match").foregroundStyle(.secondary) } }
                .frame(height: height)
                Button { after(newBranch) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus").font(.system(size: 10, weight: .bold)).frame(width: 16)
                        Text("New Branch…")
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .frame(height: Self.rowHeight)
                    .background { mark(hovered == Self.new ? 0.06 : 0) }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hover(Self.new, $0) }
                .padding(8)
            }
            .onAppear {
                // The way to the checked-out branch is open, whatever was closed last time.
                let head = model.branches.first(where: \.isHead)?.name
                closed = ClosedFolders.load(model.path, .menu).subtracting(head.map { BranchTree.folders(of: $0, pinned: model.pins) } ?? [])
                chosen = BranchTree.start(in: self.rows, searching: false)
                DispatchQueue.main.async { typing = true } // once its window has the keyboard
                show(chosen, scroll)
            }
            .onChange(of: query) {
                closedInResults = []
                chosen = BranchTree.start(in: self.rows, searching: searching)
                show(chosen, scroll)
            }
        }
        .frame(width: 300)
        .tint(.ottoAccent)
        .foregroundStyle(Color.ottoText, Color(nsColor: .secondaryLabelColor), Color(nsColor: .tertiaryLabelColor)) // a window of its own: it doesn't get the main one's
    }

    private func field(_ scroll: ScrollViewProxy) -> some View {
        HStack(spacing: 6) {
            TextField("Search Branches", text: $filter, prompt: Text("Search Branches").foregroundStyle(.tertiary))
                .textFieldStyle(.plain)
                .focused($typing)
                .onSubmit { if let row = rows.first(where: { $0.id == chosen }) { act(on: row) } }
                .onExitCommand { if filter.isEmpty { close() } else { filter = "" } }
                .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                    chosen = BranchTree.step(from: chosen, by: key.key == .upArrow ? -1 : 1, in: rows)
                    show(chosen, scroll, anchor: nil)
                    return .handled
                }
                .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
                    // In a text they move the cursor.
                    guard filter.isEmpty, let row = rows.first(where: { $0.id == chosen }), row.ref == nil,
                          row.open == (key.key == .leftArrow) else { return .ignored }
                    toggle(row.id)
                    return .handled
                }
            if !filter.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") { filter = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Show all branches (Esc)")
            }
        }
        .searchCapsule(fill: .primary.opacity(0.06)) // the light glass shows through
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    private func line(_ row: RefRow<BranchRow>) -> some View {
        Button { act(on: row) } label: {
            Group {
                if let b = row.ref { branch(b, row.label) } else { FolderLabel(row: row) }
            }
            .padding(.leading, RefIndent.of(row))
            .padding(.horizontal, 8)
            .frame(height: Self.rowHeight)
            .background { mark(row.id == chosen ? 0.12 : row.id == hovered ? 0.06 : 0) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover(row.id, $0) }
        .accessibilityValue(row.ref != nil ? Text(verbatim: "") : row.open ? Text("Expanded") : Text("Collapsed"))
        .accessibilityAddTraits(row.id == chosen ? .isSelected : [])
    }

    private func branch(_ b: BranchRow, _ label: String) -> some View {
        HStack(spacing: 4) {
            RefGlyph(kind: b.isHead ? .head : (b.remote ? .remote : .local))
            Text(label).fontWeight(b.isHead ? .semibold : .regular).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            BranchMarks(model: model, branch: b)
        }
        .help(b.isHead ? String(localized: "\(b.name) (checked out)") : b.name)
    }

    /// The sidebar's mark for the branch in view.
    private func mark(_ opacity: Double) -> some View {
        RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(opacity))
    }

    private func hover(_ id: String, _ inside: Bool) {
        if inside { hovered = id } else if hovered == id { hovered = nil }
    }

    private func act(on row: RefRow<BranchRow>) {
        chosen = row.id
        if let b = row.ref { after { model.checkout(b) } } else { toggle(row.id) }
    }

    private func toggle(_ folder: String) {
        withAnimation(.easeOut(duration: 0.15)) {
            if searching { closedInResults.formSymmetricDifference([folder]); return }
            closed = BranchTree.toggled(folder, in: .init(branches: model.branches, closed: closed, pinned: model.pins))
        }
        if !searching { ClosedFolders.save(closed, for: model.path, .menu) }
    }

    /// Closes the list first: what comes next may put a sheet or a question on the window.
    private func after(_ work: @escaping () -> Void) {
        close()
        DispatchQueue.main.async(execute: work)
    }

    /// Once the rows are laid out.
    private func show(_ row: String?, _ scroll: ScrollViewProxy, anchor: UnitPoint? = .center) {
        guard let row else { return }
        DispatchQueue.main.async { scroll.scrollTo(row, anchor: anchor) }
    }
}

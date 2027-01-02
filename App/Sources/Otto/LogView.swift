import AppKit
import OttoCore
import SwiftUI

extension LogRow: Identifiable {}

/// What the history's context menu and double-click ask for.
enum CommitAction {
    case open(String)
    case cherryPick([String])
    /// Has an agent join these commits.
    case tidy([String])
    case reset(String, ResetMode)
    case newBranch(String)
    /// Folds (true) or unfolds a merged branch, named by its first commit.
    case fold(String, Bool)
}

/// Commit history with graph. NSTableView: SwiftUI Table pads cells, which breaks graph lines between rows.
/// Row 0 is the working tree ("Uncommitted changes"); commits follow.
struct LogView: NSViewRepresentable {
    let rows: [LogRow]
    let uncommitted: Int
    let selection: HistorySelection
    /// Shrunk to a few rows while the user reads a diff; the selected commit stays in view.
    var compact = false
    /// Narrow column: title on one line, author, date and id under it.
    var twoLine = false
    let loadMore: () -> Void
    var onFocus: () -> Void = {}
    var onEscape: (() -> Void)?
    /// The branch commits are cherry-picked onto / reset; shown in the menu.
    var branch = ""
    /// No branch is checked out; the working tree's row says so.
    var detached = false
    /// Which refs are tags and remote branches; the rest are local branches.
    var tags: Set<String> = []
    var remotes: Set<String> = []
    /// Why a commit is listed, by its id: on a second line, when an agent found it.
    var reasons: [String: String] = [:]
    /// In a preview: commits that don't exist yet, and those that no branch will lead to any more.
    var coming: Set<String> = []
    var leaving: Set<String> = []
    /// Height of what lies over the last rows: they scroll out from under it.
    var covered: CGFloat = 0
    /// How far above that the rows begin to go dark.
    static let shade: CGFloat = 150
    var act: (CommitAction) -> Void = { _ in }
    let select: (HistorySelection) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// Room for a date in any month: they are longer in some languages than in others.
    private static let dateWidth: Double = {
        let widths = (1...12).compactMap { month in
            Calendar.current.date(from: DateComponents(year: 2028, month: month, day: 28, hour: 20, minute: 48)).map {
                Double(NSAttributedString(string: $0.formatted(date: .abbreviated, time: .shortened), attributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize)]).size().width)
            }
        }
        return max(150, ceil(widths.max() ?? 0) + 12)
    }()

    func makeNSView(context: Context) -> NSScrollView {
        let table = FocusTable()
        table.style = .fullWidth
        table.rowHeight = twoLine ? Coordinator.tallRowHeight : Coordinator.rowHeight
        if twoLine { table.headerView = nil }
        table.intercellSpacing = .zero
        table.backgroundColor = .clear // the glass panel shows through
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = true // ⌘/⇧-click commits to cherry-pick them together
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClick)
        table.action = #selector(Coordinator.click)
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu
        let columns: [(String, LocalizedStringResource, Double)] = [("graph", "", 40), ("summary", "Description", 420), ("author", "Author", 140),
                                                                    ("date", "Date", Self.dateWidth), ("sha", "Commit", 80)]
        for (id, title, width) in columns {
            let col = NSTableColumn(identifier: .init(id))
            col.title = String(localized: title)
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            col.headerCell.attributedStringValue = .init(string: col.title, attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.ottoHeader, .paragraphStyle: style,
            ])
            col.width = width
            col.resizingMask = id == "summary" ? [.autoresizingMask, .userResizingMask] : .userResizingMask // only the summary stretches
            col.isHidden = twoLine && id != "graph" && id != "summary"
            if id == "graph" { col.minWidth = 16 }
            table.addTableColumn(col)
        }
        context.coordinator.twoLine = twoLine
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        context.coordinator.table = table
        // Start with the keyboard in the history (↑/↓), not in the search field.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak table] in
            guard let table, let window = table.window else { return }
            window.initialFirstResponder = table
            if !(window.firstResponder is NSTableView) { window.makeFirstResponder(table) }
        }

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        if twoLine {
            scroll.automaticallyAdjustsContentInsets = false
            scroll.contentInsets = NSEdgeInsets(top: 6, left: 0, bottom: 6, right: 0) // no header above the first row
        }
        // The graph column follows the lanes of the rows on screen.
        scroll.contentView.postsFrameChangedNotifications = true
        scroll.contentView.postsBoundsChangedNotifications = true
        for name in [NSView.frameDidChangeNotification, NSView.boundsDidChangeNotification] {
            NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.resized),
                                                   name: name, object: scroll.contentView)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.loadMore = loadMore
        c.select = select
        c.act = act
        let branchChanged = c.branch != branch || c.detached != detached // named by "Uncommitted changes"
        (c.branch, c.detached) = (branch, detached)
        guard let table = c.table else { return }
        (table as? FocusTable)?.onFocus = onFocus
        (table as? FocusTable)?.onEscape = onEscape
        if c.compact != compact {
            c.compact = compact
            // After the height animation, bring the selected commit back into the smaller view.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak table] in
                if let table, table.selectedRow >= 0 { table.scrollRowToVisible(table.selectedRow) }
            }
        }
        func row(of selection: HistorySelection, in rows: [LogRow]) -> Int? {
            switch selection {
            case .uncommitted: 0
            case let .commit(id): rows.firstIndex { $0.id == id }.map { $0 + 1 }
            case .stash, .checkpoint, .branch: nil // in the sidebar, in the toolbar's menus
            }
        }
        // Reloading drops the table's selection. Selected again below, it must not pull the list back to
        // itself when more of the same history came in at the end.
        var stays = false
        if branchChanged || c.rows != rows || c.uncommitted != uncommitted || c.tags != tags || c.remotes != remotes || c.reasons != reasons || c.coming != coming || c.leaving != leaving {
            let marked = c.coming != coming || c.leaving != leaving
            (c.coming, c.leaving) = (coming, leaving)
            // What the steps change comes into sight, once the selection below has had its say.
            if marked { DispatchQueue.main.async { [weak c] in c?.showChanges() } }
            (c.tags, c.remotes) = (tags, remotes)
            stays = !branchChanged && c.selection == selection && !c.rows.isEmpty && rows.count >= c.rows.count
                && zip(c.rows, rows).allSatisfy { $0.id == $1.id } && row(of: selection, in: c.rows) != nil
            c.rows = rows
            c.uncommitted = uncommitted
            c.reasons = reasons
            table.rowHeight = twoLine || !reasons.isEmpty ? Coordinator.tallRowHeight : Coordinator.rowHeight
            table.reloadData()
            c.fitGraph()
        }
        if c.covered != covered {
            c.covered = covered
            let edge: CGFloat = twoLine ? 6 : 0
            scroll.automaticallyAdjustsContentInsets = false
            scroll.contentInsets = NSEdgeInsets(top: edge, left: 0, bottom: max(edge, covered), right: 0)
            let clip = scroll.contentView
            clip.scroll(to: clip.constrainBoundsRect(clip.bounds).origin) // back from the end, when less is covered
            scroll.reflectScrolledClipView(clip)
            // It grows with the steps it lists, and may now lie over what they change.
            c.showChanges()
        }
        // Follow the model's selection (sidebar click, parent link, ⌘1/⌘2) without echoing it back.
        let index = row(of: selection, in: rows)
        c.selection = selection
        // A multiple selection that already contains the model's commit is left alone.
        if !(index.map { table.selectedRowIndexes.contains($0) } ?? (table.selectedRow == -1)) {
            c.syncing = true
            if let index {
                table.selectRowIndexes([index], byExtendingSelection: false)
                if !stays { table.scrollRowToVisible(index) }
            } else {
                table.deselectAll(nil)
            }
            c.syncing = false
        }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        static let rowHeight: CGFloat = 24
        /// Of a row with a second line.
        static let tallRowHeight: CGFloat = 44
        /// The graph column widens for at most this many lanes; past it lanes squeeze closer.
        static let maxLanes = 10
        var rows: [LogRow] = []
        var uncommitted = 0
        var loadMore: () -> Void = {}
        var select: (HistorySelection) -> Void = { _ in }
        var syncing = false
        var compact = false
        var twoLine = false
        var act: (CommitAction) -> Void = { _ in }
        var branch = ""
        var detached = false
        var tags: Set<String> = []
        var remotes: Set<String> = []
        var reasons: [String: String] = [:]
        var coming: Set<String> = []
        var leaving: Set<String> = []
        var covered: CGFloat = 0
        /// The model's selection as of the last update.
        var selection: HistorySelection?
        weak var table: NSTableView?
        /// Lanes the graph column was last fitted to, and a width the user dragged it out to.
        private var fittedLanes = 0
        private var visibleLanes = 1
        private var widened: CGFloat?
        private var dragged = false
        /// Room per lane: narrower than GraphCell.laneWidth when the lanes on screen don't fit.
        private var spacing = GraphCell.laneWidth

        /// Lanes rows touch: each node and both ends of every edge.
        static func lanes(_ rows: some Sequence<LogRow>) -> Int {
            rows.map { r in Int(([r.col] + (r.top + r.bottom).flatMap { [$0.from, $0.to] }).max() ?? 0) + 1 }.max() ?? 1
        }

        static func graphWidth(lanes: Int) -> CGFloat { CGFloat(min(max(lanes, 1), maxLanes)) * GraphCell.laneWidth + 8 }

        /// Sizes the graph column for the rows on screen: wider at once, narrower only by two lanes or
        /// more, so scrolling doesn't make it jump. A width the user dragged it out to stays.
        func fitGraph() {
            guard let table, let column = table.tableColumns.first else { return }
            let visible = table.rows(in: table.visibleRect)
            // Table row n is rows[n - 1]; row 0 is the working tree, whose line rows[0] carries.
            let shown = rows[min(rows.count, max(0, visible.location - 1))..<min(rows.count, max(0, NSMaxRange(visible) - 1))]
            visibleLanes = Self.lanes(shown)
            if visibleLanes > fittedLanes || visibleLanes < fittedLanes - 1 {
                fittedLanes = visibleLanes
                column.width = max(Self.graphWidth(lanes: visibleLanes), widened ?? 0)
                if twoLine { fit() } else { makeRoom() }
            }
            squeeze()
        }

        /// Lanes closer together when those on screen don't fit the column; those that still don't fade out.
        private func squeeze() {
            guard let table, let column = table.tableColumns.first else { return }
            let squeezed = min(GraphCell.laneWidth, max(5, (column.width - 8) / CGFloat(visibleLanes)))
            if squeezed != spacing {
                let visible = table.rows(in: table.visibleRect)
                spacing = squeezed
                for row in visible.location..<NSMaxRange(visible) {
                    (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? GraphCell)?.spacing = squeezed
                }
            }
        }

        /// Brings the first commit that the steps add or take away into sight, clear of the dark that
        /// the history ends in under the panel for them.
        func showChanges() {
            guard let table, let first = rows.firstIndex(where: { coming.contains($0.id) || leaving.contains($0.id) }), first + 1 < table.numberOfRows else { return }
            let below = Int((covered > 0 ? LogView.shade : 0) / table.rowHeight)
            table.scrollRowToVisible(min(first + 1 + below, table.numberOfRows - 1))
            table.scrollRowToVisible(first + 1) // matters more, where there isn't room for both
        }

        @objc func resized() {
            if twoLine { fit() } else { makeRoom() }
            fitGraph()
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count + 1 }

        /// A commit that isn't made yet has nothing to show.
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { row == 0 || !coming.contains(rows[row - 1].id) }

        /// With the mouse, "did change" waits for the button to come up; this follows the press, like ↑/↓.
        func tableViewSelectionIsChanging(_ notification: Notification) { follow() }
        func tableViewSelectionDidChange(_ notification: Notification) { follow() }

        private func follow() {
            guard !syncing, let table else { return }
            // With several rows selected the detail follows the one clicked last.
            let i = table.selectedRowIndexes.contains(table.clickedRow) ? table.clickedRow : table.selectedRow
            guard i >= 0 else { return }
            let selection: HistorySelection = i == 0 ? .uncommitted : .commit(rows[i - 1].id)
            // Deferred like loadMore: the model change re-renders this table.
            DispatchQueue.main.async { [select] in select(selection) }
        }

        /// Commit ids for a menu opened on `row`: the whole selection if the row is part of it.
        private func ids(for row: Int) -> [String] {
            guard let table, row > 0 else { return [] }
            let rowsHit = table.selectedRowIndexes.contains(row) ? table.selectedRowIndexes : [row]
            return rowsHit.filter { $0 > 0 }.map { rows[$0 - 1].id }
        }

        /// A click on a folded branch's line unfolds it.
        @objc func click() {
            guard let table, table.clickedRow > 0, table.clickedColumn == 0, let event = NSApp.currentEvent else { return }
            let x = table.convert(event.locationInWindow, from: nil).x - table.rect(ofColumn: 0).minX
            let lane = UInt32(max(0, ((x - 4) / spacing).rounded(.down)))
            let r = rows[table.clickedRow - 1]
            for e in r.top + r.bottom {
                if case let .folded(branch) = e.kind, e.from == lane || e.to == lane {
                    act(.fold(branch, false))
                    return
                }
            }
        }

        @objc func doubleClick() {
            guard let table, table.clickedRow > 0, !coming.contains(rows[table.clickedRow - 1].id) else { return }
            act(.open(rows[table.clickedRow - 1].id))
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, table.clickedRow > 0 else { return }
            let row = rows[table.clickedRow - 1]
            if coming.contains(row.id) { return }
            let picked = ids(for: table.clickedRow)
            func item(_ title: String, _ action: CommitAction) -> NSMenuItem {
                let item = NSMenuItem(title: title, action: #selector(run(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = ActionBox(action)
                return item
            }
            menu.addItem(item(String(localized: "Show Full Change"), .open(row.id)))
            menu.addItem(.separator())
            menu.addItem(item(picked.count == 1
                                ? (branch.isEmpty ? String(localized: "Cherry-pick Commit") : String(localized: "Cherry-pick Commit onto \(branch)"))
                                : (branch.isEmpty ? String(localized: "Cherry-pick \(picked.count) Commits") : String(localized: "Cherry-pick \(picked.count) Commits onto \(branch)")),
                              .cherryPick(picked)))
            if picked.count > 1 { menu.addItem(item(String(localized: "Tidy Up \(picked.count) Commits…"), .tidy(picked))) }
            if picked.count == 1 {
                let reset = NSMenuItem(title: branch.isEmpty ? String(localized: "Reset to Here") : String(localized: "Reset \(branch) to Here"), action: nil, keyEquivalent: "")
                let sub = NSMenu()
                sub.addItem(item(String(localized: "Keep Changes Staged (Soft)"), .reset(row.id, .soft)))
                sub.addItem(item(String(localized: "Keep Changes Unstaged (Mixed)"), .reset(row.id, .mixed)))
                sub.addItem(item(String(localized: "Discard All Changes (Hard)…"), .reset(row.id, .hard)))
                reset.submenu = sub
                menu.addItem(reset)
                menu.addItem(.separator())
                menu.addItem(item(String(localized: "New Branch Here…"), .newBranch(row.id)))
                let copy = NSMenuItem(title: String(localized: "Copy Commit ID"), action: #selector(copyID(_:)), keyEquivalent: "")
                copy.target = self
                copy.representedObject = row.id
                menu.addItem(copy)
            }
            // Fold the branch this commit is on, or unfold the ones this merge's lines stand for.
            let folded = Set((row.top + row.bottom).compactMap { e -> String? in
                if case let .folded(branch) = e.kind, e.from == row.col || e.to == row.col { branch } else { nil }
            })
            if row.fold != nil || !folded.isEmpty { menu.addItem(.separator()) }
            if let branch = row.fold { menu.addItem(item(String(localized: "Collapse Merged Branch"), .fold(branch, true))) }
            for branch in folded.sorted() {
                menu.addItem(item(folded.count == 1 ? String(localized: "Expand Merged Branch") : String(localized: "Expand Merged Branch \(String(branch.prefix(8)))"), .fold(branch, false)))
            }
        }

        @objc private func run(_ sender: NSMenuItem) {
            if let box = sender.representedObject as? ActionBox { act(box.action) }
        }

        @objc private func copyID(_ sender: NSMenuItem) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(sender.representedObject as? String ?? "", forType: .string)
        }

        /// Two-line rows: the summary takes exactly what the graph leaves of the column.
        @objc func fit() {
            guard let table, let clip = table.enclosingScrollView?.contentView else { return }
            table.tableColumn(withIdentifier: .init("summary"))?.width = max(80, clip.bounds.width - (table.tableColumns.first?.width ?? 0))
        }

        /// The summary takes exactly what the other columns leave, so that in a narrow window the date and
        /// the id stay in sight. Columns the user has dragged stay as they are.
        private func makeRoom() {
            guard !dragged, let table, let clip = table.enclosingScrollView?.contentView, clip.bounds.width > 0,
                  let summary = table.tableColumn(withIdentifier: .init("summary")) else { return }
            let left = max(160, summary.width + clip.bounds.width - table.rect(ofColumn: table.numberOfColumns - 1).maxX)
            if abs(left - summary.width) > 0.5 { summary.width = left }
        }

        /// How many chips fit depends on the width.
        func tableViewColumnDidResize(_ notification: Notification) {
            if let table, (table.headerView?.resizedColumn ?? -1) >= 0 { dragged = true }
            if let table, table.headerView?.resizedColumn == 0, let column = table.tableColumns.first {
                // Dragged by hand: wider than the lanes need stays so; the lanes squeeze into narrower.
                widened = column.width > Self.graphWidth(lanes: fittedLanes) ? column.width : nil
                squeeze()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, let table = self.table else { return }
                let visible = table.rows(in: table.visibleRect)
                let withRefs = IndexSet((visible.location..<NSMaxRange(visible)).filter { $0 > 0 && $0 <= self.rows.count && !self.rows[$0 - 1].refs.isEmpty })
                table.reloadData(forRowIndexes: withRefs, columnIndexes: [table.column(withIdentifier: .init("summary"))])
            }
        }

        /// Used again: the table keeps every row view it is given for as long as it lives.
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let id = NSUserInterfaceItemIdentifier("row")
            let view = tableView.makeView(withIdentifier: id, owner: nil) as? MonoRowView ?? MonoRowView()
            view.identifier = id
            let commit = row > 0 && row <= rows.count ? rows[row - 1].id : ""
            view.tint = coming.contains(commit) ? NSColor.Fill.green : leaving.contains(commit) ? NSColor.Fill.red : nil
            return view
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            if row == 0 { return workingTree(tableView, column) }
            // Prefetch the next page before the end is reached. Deferred: changing the rows inside
            // this delegate call would reload the table re-entrantly (AppKit warns, later asserts).
            if row >= rows.count - 50 { DispatchQueue.main.async { [loadMore] in loadMore() } }
            let r = rows[row - 1]
            let new = coming.contains(r.id)
            let note = new ? String(localized: "to come") : leaving.contains(r.id) ? String(localized: "goes") : nil
            switch column?.identifier.rawValue {
            case "graph":
                let cell = tableView.makeView(withIdentifier: .init("graph"), owner: nil) as? GraphCell ?? GraphCell()
                cell.identifier = .init("graph")
                cell.spacing = spacing
                cell.coming = new
                cell.row = r
                return cell
            case "summary":
                let s = summary(r)
                if let reason = reasons[r.id], !reason.isEmpty {
                    s.append(subtitle(reason))
                    let cell = text(tableView, "summary", s)
                    cell.toolTip = reason
                    return cell
                }
                if twoLine {
                    let date = Date(timeIntervalSince1970: TimeInterval(r.time)).formatted(date: .abbreviated, time: .shortened)
                    s.append(subtitle(new ? note ?? "" : (note.map { $0 + "  " } ?? "") + "\(r.author), \(date)  \(r.id.prefix(8))"))
                }
                return text(tableView, "summary", s)
            case "author": return text(tableView, "author", .init(string: r.author))
            case "date":
                if let note { return text(tableView, "date", .init(string: note, attributes: [.foregroundColor: NSColor.secondaryLabelColor])) }
                let date = Date(timeIntervalSince1970: TimeInterval(r.time))
                return text(tableView, "date", .init(string: date.formatted(date: .abbreviated, time: .shortened)))
            default:
                return text(tableView, "sha", .init(string: new ? "" : String(r.id.prefix(8)), attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]))
            }
        }

        /// The second line of a two-line row.
        private func subtitle(_ line: String) -> NSAttributedString {
            .init(string: "\n" + line, attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.secondaryLabelColor,
            ])
        }

        private func workingTree(_ tableView: NSTableView, _ column: NSTableColumn?) -> NSView? {
            switch column?.identifier.rawValue {
            case "graph":
                let cell = tableView.makeView(withIdentifier: .init("graph"), owner: nil) as? GraphCell ?? GraphCell()
                cell.identifier = .init("graph")
                cell.spacing = spacing
                cell.coming = false
                cell.row = nil
                // The core gives the first row the working tree's line down to HEAD, wherever HEAD is.
                let line = rows.first?.top.first { $0.kind == .uncommitted }
                cell.workingTreeLane = line?.from ?? 0
                cell.linksDown = line != nil
                return cell
            case "summary":
                let s = Self.workingTree(changes: uncommitted, branch: branch, detached: detached)
                if twoLine { s.append(subtitle(String(localized: "Working tree"))) }
                return text(tableView, "summary", s)
            default:
                return text(tableView, column?.identifier.rawValue ?? "", .init(string: ""))
            }
        }

        /// The working tree's row: what is uncommitted and on which branch.
        static func workingTree(changes: Int, branch: String, detached: Bool) -> NSMutableAttributedString {
            let title: String
            if detached {
                title = changes == 0 ? String(localized: "No local changes on detached HEAD") : String(localized: "Uncommitted changes on detached HEAD (\(changes))")
            } else if branch.isEmpty {
                title = changes == 0 ? String(localized: "No local changes") : String(localized: "Uncommitted changes (\(changes))")
            } else {
                title = changes == 0 ? String(localized: "No local changes on \(branch)") : String(localized: "Uncommitted changes on \(branch) (\(changes))")
            }
            return NSMutableAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 0, weight: changes == 0 ? .regular : .semibold),
                .foregroundColor: changes == 0 ? NSColor.secondaryLabelColor : NSColor.ottoText,
            ])
        }

        private func summary(_ r: LogRow) -> NSMutableAttributedString {
            let s = NSMutableAttributedString()
            // Chips take up to 60% of the column, so the commit's title stays readable; "+2" stands for
            // the rest, which the details below list in full.
            var room = (table?.tableColumn(withIdentifier: .init("summary"))?.width ?? 420) * 0.6
            for (i, name) in r.refs.enumerated() {
                let (fill, ink) = NSColor.chip(tags.contains(name) ? .tag : remotes.contains(name) ? .remote : .local, lane: r.col)
                let ref = chip(name, fill: fill, ink: ink)
                room -= ref.bounds.width + 4
                if i > 0, room < 0 {
                    s.append(.init(attachment: chip("+\(r.refs.count - i)", fill: .quaternaryLabelColor, ink: .ink(on: .quaternaryLabelColor))))
                    s.append(.init(string: " "))
                    break
                }
                s.append(.init(attachment: ref))
                s.append(.init(string: " "))
            }
            if r.summary.isEmpty, coming.contains(r.id) {
                s.append(.init(string: String(localized: "No message yet"), attributes: [.foregroundColor: NSColor.secondaryLabelColor]))
                return s
            }
            var look: [NSAttributedString.Key: Any] = r.isHead ? [.font: NSFont.boldSystemFont(ofSize: 0)] : [:]
            if leaving.contains(r.id) { look.merge([.strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: NSColor.secondaryLabelColor]) { $1 } }
            s.append(.init(string: r.summary, attributes: look))
            return s
        }

        /// A ref as a capsule, like RefBadge.
        private func chip(_ name: String, fill: NSColor, ink: NSColor) -> NSTextAttachment {
            let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
            let text = (name as NSString).size(withAttributes: [.font: font])
            let size = NSSize(width: ceil(text.width) + 14, height: 16)
            let image = NSImage(size: size, flipped: false) { rect in // drawn per appearance, so light and dark both fit
                fill.setFill()
                NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
                (name as NSString).draw(at: NSPoint(x: 7, y: (rect.height - text.height) / 2),
                                        withAttributes: [.font: font, .foregroundColor: ink])
                return true
            }
            image.accessibilityDescription = name
            let chip = NSTextAttachment()
            chip.image = image
            chip.bounds = NSRect(x: 0, y: -4, width: size.width, height: size.height)
            return chip
        }

        private func text(_ table: NSTableView, _ id: String, _ value: NSAttributedString) -> NSView {
            let id = NSUserInterfaceItemIdentifier(id)
            let cell = table.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
                // A bare text field as the cell would draw its text at the row's top, off the graph's dots.
                let (cell, f) = (NSTableCellView(), RowLabel(labelWithString: ""))
                cell.identifier = id
                f.textColor = .ottoText
                f.lineBreakMode = .byTruncatingTail
                f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                f.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(f)
                cell.textField = f
                NSLayoutConstraint.activate([
                    f.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                    f.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                    f.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                ])
                return cell
            }()
            // An attributed string ignores the field's own line break mode and would wrap out of the row.
            let line = NSMutableAttributedString(attributedString: value)
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            if twoLine || !reasons.isEmpty { (style.paragraphSpacingBefore, style.lineSpacing) = (3, 0) }
            line.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: line.length))
            cell.textField?.attributedStringValue = line
            cell.toolTip = nil
            return cell
        }
    }
}

/// Draws one row of the commit graph from LogRow's col/top/bottom edges (see core/src/graph.rs).
/// Nothing is drawn outside the cell: lanes past its width fade out at the edge.
final class GraphCell: NSView {
    static let laneWidth: CGFloat = 14
    var row: LogRow? { didSet { needsDisplay = true } }
    /// Room per lane, squeezed when the lanes don't fit the column.
    var spacing = laneWidth { didSet { if spacing != oldValue { needsDisplay = true } } }
    /// Drawn instead of a commit when `row` is nil: the working tree, above HEAD.
    var workingTreeLane: UInt32 = 0
    var linksDown = false
    /// The commit isn't made yet: a dashed ring.
    var coming = false { didSet { if coming != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { fatalError() }

    func x(_ lane: UInt32) -> CGFloat { CGFloat(lane) * spacing + spacing / 2 + 4 }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clip(to: bounds)
        let h = bounds.height, mid = h / 2
        func color(_ lane: UInt32) -> CGColor { NSColor.lane(lane).cgColor }
        func dashed(_ from: CGPoint, _ to: CGPoint) {
            ctx.setStrokeColor(NSColor.secondaryLabelColor.cgColor)
            ctx.setLineWidth(1.5)
            ctx.setLineDash(phase: 0, lengths: [2, 2])
            ctx.move(to: from)
            ctx.addLine(to: to)
            ctx.strokePath()
            ctx.setLineDash(phase: 0, lengths: [])
        }
        guard let row else {
            let cx = x(workingTreeLane)
            if linksDown { dashed(CGPoint(x: cx, y: mid + 4), CGPoint(x: cx, y: h)) }
            ctx.setStrokeColor(NSColor.secondaryLabelColor.cgColor)
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: CGRect(x: cx - 4, y: mid - 4, width: 8, height: 8))
            return
        }

        let edges = row.top.map { ($0, CGFloat(0), mid, $0.from) } + row.bottom.map { ($0, mid, h, $0.to) }
        let widest = edges.map { max($0.0.from, $0.0.to) }.max().map { max($0, row.col) } ?? row.col
        let cut = x(widest) + 5 > bounds.width
        if cut { ctx.beginTransparencyLayer(auxiliaryInfo: nil) }
        // Lanes that go straight down are nearly all there is in a busy history, dozens in a row: filled as
        // rectangles, together for each colour, and not at all past the edge.
        var straight: [NSColor: [CGRect]] = [:]
        for (e, y0, y1, lane) in edges where e.from == e.to && e.kind == .parent && x(lane) - 1 < bounds.width {
            straight[.lane(lane), default: []].append(CGRect(x: x(lane) - 1, y: y0, width: 2, height: y1 - y0))
        }
        for (color, lines) in straight {
            ctx.setFillColor(color.cgColor)
            ctx.fill(lines)
        }
        ctx.setLineWidth(2)
        ctx.setLineCap(.round)
        for (e, y0, y1, lane) in edges where e.from != e.to || e.kind != .parent {
            if e.kind == .uncommitted { // the working tree's line down to HEAD
                dashed(CGPoint(x: x(e.from), y: y0), CGPoint(x: x(e.to), y: e.to == row.col && y1 == mid ? mid - 5 : y1))
                continue
            }
            ctx.setLineWidth(2)
            ctx.setStrokeColor(color(lane))
            ctx.move(to: CGPoint(x: x(e.from), y: y0))
            // Vertical lanes stay straight; lane changes curve.
            ctx.addCurve(to: CGPoint(x: x(e.to), y: y1),
                         control1: CGPoint(x: x(e.from), y: (y0 + y1) / 2),
                         control2: CGPoint(x: x(e.to), y: (y0 + y1) / 2))
            ctx.strokePath()
            // A folded branch: an arrow where its line leaves the merge and where it arrives.
            if case .folded = e.kind {
                if y0 == mid, e.from == row.col { arrow(ctx, at: CGPoint(x: x(e.to), y: h - 5), down: true) }
                if y1 == mid, e.to == row.col { arrow(ctx, at: CGPoint(x: x(e.from), y: 5), down: false) }
            }
        }
        if cut { // lanes go on past the column: fade them out at its edge
            ctx.setBlendMode(.destinationOut)
            let fade = CGGradient(colorsSpace: nil, colors: [NSColor.black.withAlphaComponent(0).cgColor, NSColor.black.cgColor] as CFArray,
                                  locations: [0, 1])!
            ctx.drawLinearGradient(fade, start: CGPoint(x: bounds.width - 12, y: 0), end: CGPoint(x: bounds.width, y: 0), options: [])
            ctx.endTransparencyLayer()
            ctx.setBlendMode(.normal)
        }
        // The commit itself is never cut: past the edge it stays at the edge, as a marker.
        let r: CGFloat = row.isHead ? 5 : 4
        let node = CGRect(x: min(x(row.col), bounds.width - r - 1) - r, y: mid - r, width: r * 2, height: r * 2)
        if coming {
            ctx.setFillColor(NSColor.ottoPaper.cgColor)
            ctx.fillEllipse(in: node)
            ctx.setStrokeColor(NSColor.Fill.green.cgColor)
            ctx.setLineWidth(2)
            ctx.setLineCap(.butt) // the lines' round ends would fill the gaps
            ctx.setLineDash(phase: 0, lengths: [3, 2])
            ctx.strokeEllipse(in: node)
            return
        }
        ctx.setFillColor(color(row.col))
        ctx.fillEllipse(in: node)
        if row.isHead {
            ctx.setStrokeColor(NSColor.textBackgroundColor.cgColor)
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: node.insetBy(dx: 1.5, dy: 1.5))
        }
    }

    /// A small chevron on a folded branch's line; clicking the line unfolds it.
    private func arrow(_ ctx: CGContext, at p: CGPoint, down: Bool) {
        let d: CGFloat = down ? 1 : -1, w = min(4, spacing / 2)
        ctx.setLineWidth(1.5)
        ctx.move(to: CGPoint(x: p.x - w, y: p.y - 2 * d))
        ctx.addLine(to: CGPoint(x: p.x, y: p.y + 2 * d))
        ctx.addLine(to: CGPoint(x: p.x + w, y: p.y - 2 * d))
        ctx.strokePath()
    }
}

/// Draws its chips in their own colours: a vibrant label would lighten them, and the text on them
/// would lose its contrast.
final class RowLabel: NSTextField {
    override var allowsVibrancy: Bool { false }
}

/// Carries a CommitAction through NSMenuItem.representedObject.
final class ActionBox: NSObject {
    let action: CommitAction
    init(_ action: CommitAction) { self.action = action }
}

/// Selection in ink instead of the system's blue; text keeps its own colours on it.
final class MonoRowView: NSTableRowView {
    override var isEmphasized: Bool { get { false } set {} }
    /// Behind a row that a preview adds or takes away.
    var tint: NSColor? { didSet { if tint != oldValue { needsDisplay = true } } }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        guard let tint else { return }
        tint.withAlphaComponent(0.16).setFill()
        bounds.fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.16).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 5, yRadius: 5).fill()
    }
}

/// Which branches the history shows, over its graph: quiet, an outline until it leaves out some branches.
/// Also in the View menu, with ⌥⌘1–3.
struct ScopeMenu: View {
    let model: RepoModel

    var body: some View {
        Menu {
            Section("History") {
                ForEach(LogScope.choices, id: \.key) { Toggle($0.scope.title, isOn: model.scopeItem($0.scope)) }
            }
        } label: {
            Image(systemName: model.scope == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(.secondary)
        .padding(.leading, 8)
        .help(String(localized: "Branches in the history: \(model.scope.title) (⌥⌘1, ⌥⌘2, ⌥⌘3)"))
        .accessibilityLabel(Text("History"))
    }
}

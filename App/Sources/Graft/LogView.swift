import AppKit
import GraftCore
import SwiftUI

extension LogRow: Identifiable {}

/// What the history's context menu and double-click ask for.
enum CommitAction {
    case open(String)
    case cherryPick([String])
    case reset(String, ResetMode)
    case newBranch(String)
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
    /// The branch commits are cherry-picked onto / reset; shown in the menu.
    var branch = ""
    /// Which refs are tags and remote branches; the rest are local branches.
    var tags: Set<String> = []
    var remotes: Set<String> = []
    var act: (CommitAction) -> Void = { _ in }
    let select: (HistorySelection) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = FocusTable()
        table.style = .fullWidth
        table.rowHeight = twoLine ? 44 : Coordinator.rowHeight
        if twoLine { table.headerView = nil }
        table.intercellSpacing = .zero
        table.backgroundColor = .clear // the glass panel shows through
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = true // ⌘/⇧-click commits to cherry-pick them together
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClick)
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu
        for (id, title, width) in [("graph", "", 40.0), ("summary", "Description", 420), ("author", "Author", 140),
                                   ("date", "Date", 150), ("sha", "Commit", 80)] {
            let col = NSTableColumn(identifier: .init(id))
            col.title = title
            col.width = width
            col.resizingMask = id == "summary" ? [.autoresizingMask, .userResizingMask] : .userResizingMask // only the summary stretches
            col.isHidden = twoLine && id != "graph" && id != "summary"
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
            scroll.contentView.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.fit),
                                                   name: NSView.frameDidChangeNotification, object: scroll.contentView)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.loadMore = loadMore
        c.select = select
        c.act = act
        let branchChanged = twoLine && c.branch != branch // shown under "Uncommitted changes"
        c.branch = branch
        guard let table = c.table else { return }
        (table as? FocusTable)?.onFocus = onFocus
        if c.compact != compact {
            c.compact = compact
            // After the height animation, bring the selected commit back into the smaller view.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak table] in
                if let table, table.selectedRow >= 0 { table.scrollRowToVisible(table.selectedRow) }
            }
        }
        if branchChanged || c.rows != rows || c.uncommitted != uncommitted || c.tags != tags || c.remotes != remotes {
            (c.tags, c.remotes) = (tags, remotes)
            c.rows = rows
            c.uncommitted = uncommitted
            let lanes = rows.map { r in ([r.col] + r.top.map(\.from) + r.bottom.map(\.to)).max() ?? 0 }.max() ?? 0
            table.tableColumns.first?.width = CGFloat(lanes + 1) * GraphCell.laneWidth + 8
            if twoLine { c.fit() }
            table.reloadData()
        }
        // Follow the model's selection (sidebar click, parent link, ⌘1/⌘2) without echoing it back.
        let index: Int? = switch selection {
        case .uncommitted: 0
        case let .commit(id): rows.firstIndex { $0.id == id }.map { $0 + 1 }
        case .stash: nil // listed in the sidebar
        }
        // A multiple selection that already contains the model's commit is left alone.
        if !(index.map { table.selectedRowIndexes.contains($0) } ?? (table.selectedRow == -1)) {
            c.syncing = true
            if let index {
                table.selectRowIndexes([index], byExtendingSelection: false)
                table.scrollRowToVisible(index)
            } else {
                table.deselectAll(nil)
            }
            c.syncing = false
        }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        static let rowHeight: CGFloat = 24
        var rows: [LogRow] = []
        var uncommitted = 0
        var loadMore: () -> Void = {}
        var select: (HistorySelection) -> Void = { _ in }
        var syncing = false
        var compact = false
        var twoLine = false
        var act: (CommitAction) -> Void = { _ in }
        var branch = ""
        var tags: Set<String> = []
        var remotes: Set<String> = []
        weak var table: NSTableView?

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count + 1 }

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

        @objc func doubleClick() {
            guard let table, table.clickedRow > 0 else { return }
            act(.open(rows[table.clickedRow - 1].id))
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, table.clickedRow > 0 else { return }
            let row = rows[table.clickedRow - 1]
            let picked = ids(for: table.clickedRow)
            let onto = branch.isEmpty ? "" : " onto \(branch)"
            func item(_ title: String, _ action: CommitAction) -> NSMenuItem {
                let item = NSMenuItem(title: title, action: #selector(run(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = ActionBox(action)
                return item
            }
            menu.addItem(item("Show Full Change", .open(row.id)))
            menu.addItem(.separator())
            menu.addItem(item(picked.count == 1 ? "Cherry-pick Commit\(onto)" : "Cherry-pick \(picked.count) Commits\(onto)",
                              .cherryPick(picked)))
            if picked.count == 1 {
                let reset = NSMenuItem(title: branch.isEmpty ? "Reset to Here" : "Reset \(branch) to Here", action: nil, keyEquivalent: "")
                let sub = NSMenu()
                sub.addItem(item("Keep Changes Staged (Soft)", .reset(row.id, .soft)))
                sub.addItem(item("Keep Changes Unstaged (Mixed)", .reset(row.id, .mixed)))
                sub.addItem(item("Discard All Changes (Hard)…", .reset(row.id, .hard)))
                reset.submenu = sub
                menu.addItem(reset)
                menu.addItem(.separator())
                menu.addItem(item("New Branch Here…", .newBranch(row.id)))
                let copy = NSMenuItem(title: "Copy Commit ID", action: #selector(copyID(_:)), keyEquivalent: "")
                copy.target = self
                copy.representedObject = row.id
                menu.addItem(copy)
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

        /// How many chips fit depends on the width.
        func tableViewColumnDidResize(_ notification: Notification) {
            DispatchQueue.main.async { [weak self] in
                guard let self, let table = self.table else { return }
                let visible = table.rows(in: table.visibleRect)
                let withRefs = IndexSet((visible.location..<NSMaxRange(visible)).filter { $0 > 0 && $0 <= self.rows.count && !self.rows[$0 - 1].refs.isEmpty })
                table.reloadData(forRowIndexes: withRefs, columnIndexes: [table.column(withIdentifier: .init("summary"))])
            }
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { MonoRowView() }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            if row == 0 { return workingTree(tableView, column) }
            // Prefetch the next page before the end is reached. Deferred: changing the rows inside
            // this delegate call would reload the table re-entrantly (AppKit warns, later asserts).
            if row >= rows.count - 50 { DispatchQueue.main.async { [loadMore] in loadMore() } }
            let r = rows[row - 1]
            switch column?.identifier.rawValue {
            case "graph":
                let cell = tableView.makeView(withIdentifier: .init("graph"), owner: nil) as? GraphCell ?? GraphCell()
                cell.identifier = .init("graph")
                cell.row = r
                return cell
            case "summary":
                let s = summary(r)
                if twoLine {
                    let date = Date(timeIntervalSince1970: TimeInterval(r.time)).formatted(date: .abbreviated, time: .shortened)
                    s.append(subtitle("\(r.author), \(date)  \(r.id.prefix(8))"))
                }
                return text(tableView, "summary", s)
            case "author": return text(tableView, "author", .init(string: r.author))
            case "date":
                let date = Date(timeIntervalSince1970: TimeInterval(r.time))
                return text(tableView, "date", .init(string: date.formatted(date: .abbreviated, time: .shortened)))
            default:
                return text(tableView, "sha", .init(string: String(r.id.prefix(8)), attributes: [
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
                cell.row = nil
                cell.workingTreeLane = rows.first?.isHead == true ? rows[0].col : 0
                cell.linksDown = rows.first?.isHead == true
                return cell
            case "summary":
                let title = uncommitted == 0 ? "No local changes" : "Uncommitted changes (\(uncommitted))"
                let s = NSMutableAttributedString(string: title, attributes: [
                    .font: NSFont.systemFont(ofSize: 0, weight: uncommitted == 0 ? .regular : .semibold),
                    .foregroundColor: uncommitted == 0 ? NSColor.secondaryLabelColor : NSColor.labelColor,
                ])
                if twoLine { s.append(subtitle(branch.isEmpty ? "Working tree" : "Working tree on \(branch)")) }
                return text(tableView, "summary", s)
            default:
                return text(tableView, column?.identifier.rawValue ?? "", .init(string: ""))
            }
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
            s.append(.init(string: r.summary, attributes: r.isHead ? [.font: NSFont.boldSystemFont(ofSize: 0)] : [:]))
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
            if twoLine { (style.paragraphSpacingBefore, style.lineSpacing) = (3, 0) }
            line.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: line.length))
            cell.textField?.attributedStringValue = line
            return cell
        }
    }
}

/// Draws one row of the commit graph from LogRow's col/top/bottom edges (see core/src/graph.rs).
final class GraphCell: NSView {
    static let laneWidth: CGFloat = 14
    var row: LogRow? { didSet { needsDisplay = true } }
    /// Drawn instead of a commit when `row` is nil: the working tree, above HEAD.
    var workingTreeLane: UInt32 = 0
    var linksDown = false

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let h = bounds.height, mid = h / 2
        func x(_ lane: UInt32) -> CGFloat { CGFloat(lane) * Self.laneWidth + Self.laneWidth / 2 + 4 }
        func color(_ lane: UInt32) -> CGColor { NSColor.lane(lane).cgColor }
        guard let row else {
            let cx = x(workingTreeLane)
            ctx.setStrokeColor(NSColor.secondaryLabelColor.cgColor)
            ctx.setLineWidth(1.5)
            if linksDown {
                ctx.setLineDash(phase: 0, lengths: [2, 2])
                ctx.move(to: CGPoint(x: cx, y: mid + 4))
                ctx.addLine(to: CGPoint(x: cx, y: h))
                ctx.strokePath()
                ctx.setLineDash(phase: 0, lengths: [])
            }
            ctx.strokeEllipse(in: CGRect(x: cx - 4, y: mid - 4, width: 8, height: 8))
            return
        }

        ctx.setLineWidth(2)
        ctx.setLineCap(.round)
        for (e, y0, y1, lane) in row.top.map({ ($0, CGFloat(0), mid, $0.from) })
            + row.bottom.map({ ($0, mid, h, $0.to) }) {
            ctx.setStrokeColor(color(lane))
            ctx.move(to: CGPoint(x: x(e.from), y: y0))
            // Vertical lanes stay straight; lane changes curve.
            ctx.addCurve(to: CGPoint(x: x(e.to), y: y1),
                         control1: CGPoint(x: x(e.from), y: (y0 + y1) / 2),
                         control2: CGPoint(x: x(e.to), y: (y0 + y1) / 2))
            ctx.strokePath()
        }
        let r: CGFloat = row.isHead ? 5 : 4
        let node = CGRect(x: x(row.col) - r, y: mid - r, width: r * 2, height: r * 2)
        ctx.setFillColor(color(row.col))
        ctx.fillEllipse(in: node)
        if row.isHead {
            ctx.setStrokeColor(NSColor.textBackgroundColor.cgColor)
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: node.insetBy(dx: 1.5, dy: 1.5))
        }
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

    override func drawSelection(in dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.16).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 5, yRadius: 5).fill()
    }
}

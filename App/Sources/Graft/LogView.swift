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
    let loadMore: () -> Void
    var onFocus: () -> Void = {}
    /// The branch commits are cherry-picked onto / reset; shown in the menu.
    var branch = ""
    var act: (CommitAction) -> Void = { _ in }
    let select: (HistorySelection) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = FocusTable()
        table.style = .fullWidth
        table.rowHeight = Coordinator.rowHeight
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
            table.addTableColumn(col)
        }
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        context.coordinator.table = table
        // Start with the keyboard in the history (↑/↓), not in the island's search field.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak table] in
            if let table, let window = table.window, !(window.firstResponder is NSTableView) { window.makeFirstResponder(table) }
        }

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.loadMore = loadMore
        c.select = select
        c.act = act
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
        if c.rows != rows || c.uncommitted != uncommitted {
            c.rows = rows
            c.uncommitted = uncommitted
            let lanes = rows.map { r in ([r.col] + r.top.map(\.from) + r.bottom.map(\.to)).max() ?? 0 }.max() ?? 0
            table.tableColumns.first?.width = CGFloat(lanes + 1) * GraphCell.laneWidth + 8
            table.reloadData()
        }
        // Follow the model's selection (sidebar click, parent link, ⌘1/⌘2) without echoing it back.
        let index: Int? = switch selection {
        case .uncommitted: 0
        case let .commit(id): rows.firstIndex { $0.id == id }.map { $0 + 1 }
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
        var act: (CommitAction) -> Void = { _ in }
        var branch = ""
        weak var table: NSTableView?

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count + 1 }

        func tableViewSelectionDidChange(_ notification: Notification) {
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
            menu.addItem(item("Open in New Window", .open(row.id)))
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
            case "summary": return text(tableView, "summary", summary(r))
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
                return text(tableView, "summary", .init(string: title, attributes: [
                    .font: NSFont.systemFont(ofSize: 0, weight: uncommitted == 0 ? .regular : .semibold),
                    .foregroundColor: uncommitted == 0 ? NSColor.secondaryLabelColor : NSColor.labelColor,
                ]))
            default:
                return text(tableView, column?.identifier.rawValue ?? "", .init(string: ""))
            }
        }

        private func summary(_ r: LogRow) -> NSAttributedString {
            let s = NSMutableAttributedString()
            for name in r.refs {
                s.append(.init(string: " \(name) ", attributes: [
                    .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold),
                    // Branches: ink with paper text; tags: a light grey chip.
                    .foregroundColor: name.hasPrefix("v") ? NSColor.labelColor : NSColor.graftOnAccent,
                    .backgroundColor: name.hasPrefix("v") ? NSColor.quaternaryLabelColor : NSColor.graftAccent,
                ]))
                s.append(.init(string: " "))
            }
            s.append(.init(string: r.summary, attributes: r.isHead ? [.font: NSFont.boldSystemFont(ofSize: 0)] : [:]))
            return s
        }

        private func text(_ table: NSTableView, _ id: String, _ value: NSAttributedString) -> NSView {
            let id = NSUserInterfaceItemIdentifier(id)
            let field = table.makeView(withIdentifier: id, owner: nil) as? NSTextField ?? {
                let f = NSTextField(labelWithString: "")
                f.identifier = id
                f.lineBreakMode = .byTruncatingTail
                return f
            }()
            field.attributedStringValue = value
            return field
        }
    }
}

/// Draws one row of the commit graph from LogRow's col/top/bottom edges (see core/src/graph.rs).
final class GraphCell: NSView {
    static let laneWidth: CGFloat = 14
    // The first lane (usually the main line) is ink; the others keep hues so lanes stay apart.
    private static let colors: [NSColor] = [.graftAccent, .systemOrange, .systemBlue, .systemPink, .systemPurple,
                                            .systemTeal, .systemYellow, .systemRed]
    var row: LogRow? { didSet { needsDisplay = true } }
    /// Drawn instead of a commit when `row` is nil: the working tree, above HEAD.
    var workingTreeLane: UInt32 = 0
    var linksDown = false

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let h = bounds.height, mid = h / 2
        func x(_ lane: UInt32) -> CGFloat { CGFloat(lane) * Self.laneWidth + Self.laneWidth / 2 + 4 }
        func color(_ lane: UInt32) -> CGColor { Self.colors[Int(lane) % Self.colors.count].cgColor }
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

/// Carries a CommitAction through NSMenuItem.representedObject.
final class ActionBox: NSObject {
    let action: CommitAction
    init(_ action: CommitAction) { self.action = action }
}

/// Selection in ink instead of the system's blue; text keeps its own colours on it.
final class MonoRowView: NSTableRowView {
    override var isEmphasized: Bool { get { false } set {} }

    override func drawSelection(in dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.13).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 5, yRadius: 5).fill()
    }
}

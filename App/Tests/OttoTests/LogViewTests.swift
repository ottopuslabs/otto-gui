import AppKit
import OttoCore
import Testing
@testable import Otto

/// The history table on made-up rows, without a window.
@MainActor struct LogViewTests {
    /// A commit at `col` whose lines run straight down `lanes` (and an edge to `to`, if given).
    static func row(_ n: Int, col: UInt32 = 0, lanes: [UInt32] = [0], to: UInt32? = nil) -> LogRow {
        let straight = lanes.map { Edge(from: $0, to: $0, kind: .parent) }
        return LogRow(id: String(format: "%040x", n), summary: "c\(n)", author: "t", time: 0, refs: [], isHead: false,
                      col: col, top: straight, bottom: straight + (to.map { [Edge(from: col, to: $0, kind: .parent)] } ?? []),
                      fold: nil)
    }

    /// A coordinator with a table like LogView's, `height` points tall.
    static func table(_ rows: [LogRow], twoLine: Bool = false, height: CGFloat = 300) -> (LogView.Coordinator, NSTableView) {
        let c = LogView.Coordinator()
        c.twoLine = twoLine
        c.rows = rows
        let table = NSTableView()
        table.rowHeight = twoLine ? 44 : LogView.Coordinator.rowHeight
        table.intercellSpacing = .zero
        for (id, width) in [("graph", 40.0), ("summary", 420)] {
            let col = NSTableColumn(identifier: .init(id))
            col.width = width
            table.addTableColumn(col)
        }
        table.dataSource = c
        table.delegate = c
        c.table = table
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: height))
        scroll.documentView = table
        table.reloadData()
        table.frame.size.width = 600
        scroll.layoutSubtreeIfNeeded()
        return (c, table)
    }

    func title(twoLine: Bool, branch: String = "main", detached: Bool = false, changes: Int = 5) -> String {
        let (c, table) = Self.table([Self.row(1)], twoLine: twoLine)
        (c.branch, c.detached, c.uncommitted) = (branch, detached, changes)
        let cell = c.tableView(table, viewFor: table.tableColumn(withIdentifier: .init("summary")), row: 0) as? NSTableCellView
        return cell?.textField?.stringValue ?? ""
    }

    @Test func uncommittedRowNamesTheBranch() {
        #expect(title(twoLine: false) == "Uncommitted changes on main (5)")
        #expect(title(twoLine: true) == "Uncommitted changes on main (5)\nWorking tree")
        #expect(title(twoLine: false, detached: true) == "Uncommitted changes on detached HEAD (5)")
        #expect(title(twoLine: true, detached: true) == "Uncommitted changes on detached HEAD (5)\nWorking tree")
        #expect(title(twoLine: false, changes: 0) == "No local changes on main")
    }

    @Test func rowViewsAreUsedAgain() {
        let (_, table) = Self.table((1...200).map { Self.row($0) })
        var seen: [NSTableRowView] = []
        for row in Array(0...80) + (0...80).reversed() + Array(0...80) {
            table.selectRowIndexes([row], byExtendingSelection: false)
            table.scrollRowToVisible(row)
            table.enclosingScrollView?.layoutSubtreeIfNeeded()
            if let view = table.rowView(atRow: row, makeIfNecessary: true), !seen.contains(where: { $0 === view }) { seen.append(view) }
        }
        #expect(seen.count < 40, "one for each row on screen and a few more, not one for each step")
    }

    @Test func lanesCountBothEndsOfEveryEdge() {
        // A merge line out to lane 6 in the bottom half, and one coming in from lane 8 in the top.
        var r = Self.row(1, lanes: [0], to: 6)
        #expect(LogView.Coordinator.lanes([r]) == 7)
        r.top.append(Edge(from: 8, to: 0, kind: .parent))
        #expect(LogView.Coordinator.lanes([r]) == 9)
        #expect(LogView.Coordinator.lanes([LogRow]()) == 1)
    }

    @Test func graphColumnFitsTheLanesOnScreenUpToTheCap() {
        let width = { (lanes: Int) in CGFloat(lanes) * GraphCell.laneWidth + 8 }
        // Three lanes at the top, twelve far below, out of sight.
        let rows = (1...30).map { Self.row($0, lanes: [0, 1, 2]) } + (31...200).map { Self.row($0, lanes: Array(0...11)) }
        let (c, table) = Self.table(rows)
        c.fitGraph()
        let graph = table.tableColumns[0]
        #expect(graph.width == width(3))

        // Scrolled to the wide rows: as wide as the cap allows, and the lanes squeezed into it.
        table.scrollRowToVisible(150)
        c.fitGraph()
        #expect(graph.width == width(LogView.Coordinator.maxLanes))
        let cell = table.view(atColumn: 0, row: 150, makeIfNecessary: true) as? GraphCell
        #expect(cell.map { $0.x(11) + 4 <= graph.width } == true, "the last lane's node is inside the column")

        // Back up it narrows again; one lane fewer leaves it as it is, so scrolling doesn't make it jump.
        table.scrollRowToVisible(0)
        c.fitGraph()
        #expect(graph.width == width(3))
        c.rows = (1...30).map { Self.row($0, lanes: [0, 1]) }
        c.fitGraph()
        #expect(graph.width == width(3))
        #expect(GraphCell().clipsToBounds, "nothing drawn outside the column")
    }

}

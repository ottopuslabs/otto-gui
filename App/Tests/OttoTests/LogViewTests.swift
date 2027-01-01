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

    /// A graph cell as it is drawn, one pixel a point.
    static func drawn(_ row: LogRow, width: Int) -> NSBitmapImageRep {
        let cell = GraphCell(frame: NSRect(x: 0, y: 0, width: width, height: 24))
        cell.row = row
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 24, bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        cell.cacheDisplay(in: cell.bounds, to: image)
        return image
    }

    @Test func lanesGoDownUnbroken() {
        let cell = GraphCell()
        let image = Self.drawn(Self.row(1, col: 1, lanes: [0, 1, 2, 8]), width: 120)
        for lane in [0, 2, 8] as [UInt32] {
            let colors = (0..<24).map { image.colorAt(x: Int(cell.x(lane)), y: $0) }
            #expect(colors.allSatisfy { ($0?.alphaComponent ?? 0) > 0.9 }, "lane \(lane)")
            #expect(Set(colors.compactMap { $0 }).count == 1, "one colour, lane \(lane)")
        }
        #expect(image.colorAt(x: Int(cell.x(5)), y: 12)?.alphaComponent == 0, "no line where no lane is")
        // Lanes past the edge: those that fit are still there.
        let cut = Self.drawn(Self.row(1, lanes: Array(0..<40)), width: 60)
        #expect((cut.colorAt(x: Int(cell.x(1)), y: 3)?.alphaComponent ?? 0) > 0.9)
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

    /// Without an identifier the table can't hand a row view out again, and in a window it keeps each one.
    @Test func rowViewsCanBeUsedAgain() {
        let (c, table) = Self.table((1...3).map { Self.row($0) })
        #expect(c.tableView(table, rowViewForRow: 1)?.identifier != nil)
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

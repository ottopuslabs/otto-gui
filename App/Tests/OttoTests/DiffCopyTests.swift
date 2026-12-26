import AppKit
import OttoCore
import Testing
@testable import Otto

/// Selecting and copying lines of a diff. `line n` is the nth line of its hunk; row 0 is the hunk's header.
@MainActor struct DiffCopyTests {
    static let hunks = [DiffStepsTests.hunk([.context, .removed, .removed, .added, .context]), DiffStepsTests.hunk([.added])]

    @Test func copiesLinesInOrderWithoutHeaders() {
        let (c, _) = DiffStepsTests.coordinator(Self.hunks)
        #expect(c.text(rows: IndexSet([5, 1, 2])) == "line 0\nline 1\nline 4")
        #expect(c.text(rows: IndexSet(0..<c.items.count)) == "line 0\nline 1\nline 2\nline 3\nline 4\nline 0")
        #expect(c.text(rows: IndexSet(integer: 0)) == nil)
        #expect(c.text(rows: IndexSet()) == nil)
    }

    @Test func aPairGivesItsNewSide() {
        let (c, _) = DiffStepsTests.coordinator(Self.hunks, split: true)
        // header, context, removed 1 beside added 3, removed 2 alone, context
        #expect(c.text(rows: IndexSet(1...4)) == "line 0\nline 3\nline 2\nline 4")
    }

    /// Also without buttons, as in a commit. The buttons act on changed lines only.
    @Test func unchangedLinesAreSelectedButNotPicked() throws {
        for split in [false, true] {
            let (c, scroll) = DiffStepsTests.coordinator(Self.hunks, split: split)
            let table = try #require(scroll.documentView as? NSTableView)
            #expect(!c.tableView(table, shouldSelectRow: 0))
            #expect(c.tableView(table, shouldSelectRow: 1))
            table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
            c.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification, object: table))
            #expect(c.picked.isEmpty)
            table.selectRowIndexes(IndexSet([1, 2]), byExtendingSelection: false)
            c.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification, object: table))
            #expect(c.picked == [0: split ? [1, 3] : [1]])
        }
    }

    @Test func copyIsOfferedOnlyWithSomethingToCopy() {
        let table = FocusTable()
        let item = NSMenuItem(title: "", action: #selector(FocusTable.copy(_:)), keyEquivalent: "c")
        #expect(!table.validateUserInterfaceItem(item))
        table.copyText = { $0.isEmpty ? nil : "x" }
        #expect(!table.validateUserInterfaceItem(item))
        table.copyText = { _ in "x" }
        #expect(table.validateUserInterfaceItem(item))
    }
}

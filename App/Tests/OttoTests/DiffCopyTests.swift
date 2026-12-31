import AppKit
import OttoCore
import SwiftUI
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
        table.copyText = { rows, _ in rows.isEmpty ? nil : "x" }
        #expect(!table.validateUserInterfaceItem(item))
        table.copyText = { _, _ in "x" }
        #expect(table.validateUserInterfaceItem(item))
    }

    /// Rows, side by side: header, context, removed 1 beside added 3, removed 2 alone, context, header, added.
    @Test func sideBySideTheSideThatIsPressedIsCopied() throws {
        let (c, scroll) = DiffStepsTests.coordinator(Self.hunks, split: true)
        let table = try #require(scroll.documentView as? NSTableView), right = table.bounds.width - 10
        func select(_ rows: ClosedRange<Int>) { table.selectRowIndexes(IndexSet(integersIn: rows), byExtendingSelection: false) }
        c.press(row: 1, x: 10, extending: false)
        select(1...4)
        #expect(c.text(rows: table.selectedRowIndexes) == "line 0\nline 1\nline 2\nline 4")
        c.press(row: 1, x: right, extending: true)
        #expect(c.side == .old, "⇧ and ⌘ stay on the side")
        c.press(row: 0, x: right, extending: false)
        #expect(c.side == .old, "a hunk's title has no sides")
        c.press(row: 1, x: right, extending: false)
        #expect(c.text(rows: table.selectedRowIndexes) == "line 0\nline 3\nline 4", "nothing of the old side")
        c.press(row: 3, x: right, extending: false)
        #expect(c.side == .old, "pressed where the new side is empty")
        #expect(c.text(rows: IndexSet(integer: 2), at: right) == "line 3", "the line under the pointer, for the menu")
    }

    /// Staging takes both sides of a change, whichever one is copied.
    @Test func theButtonsKeepBothSides() throws {
        let (c, scroll) = DiffStepsTests.coordinator(Self.hunks, split: true)
        let table = try #require(scroll.documentView as? NSTableView)
        c.press(row: 2, x: 10, extending: false)
        table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        c.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification, object: table))
        #expect(c.picked == [0: [1, 3]])
        #expect(c.copying?.hunk == 0 && c.copying?.lines == 1)
    }

    /// A card that arrives moves the rows; what is selected stays the same lines.
    @Test func theSelectedLinesStayWhenRowsMove() throws {
        for split in [false, true] {
            let (c, scroll) = DiffStepsTests.coordinator(Self.hunks, split: split)
            let table = try #require(scroll.documentView as? NSTableView)
            c.press(row: 1, x: 10, extending: false)
            table.selectRowIndexes(IndexSet([1, 2]), byExtendingSelection: false)
            let text = c.text(rows: table.selectedRowIndexes), lines = c.selectedLines()
            c.suggestions = [ReviewItem(comment: ReviewComment(path: "f", line: 99, removed: false, code: "gone", severity: .high, title: "t", body: "", suggestion: nil, original: nil))]
            c.rebuild()
            table.reloadData()
            c.select(lines)
            #expect(table.selectedRowIndexes == IndexSet([2, 3]), "one card above everything")
            #expect(c.text(rows: table.selectedRowIndexes) == text)
            c.select([])
            #expect(table.selectedRowIndexes.isEmpty && c.copying == nil)
        }
    }

    /// To one column and back.
    @Test func theOldSideStaysChosenInTheOtherLayout() throws {
        let (c, scroll) = DiffStepsTests.coordinator(Self.hunks, split: true)
        let table = try #require(scroll.documentView as? NSTableView)
        c.press(row: 2, x: 10, extending: false)
        table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        for split in [false, true] {
            let lines = c.selectedLines()
            c.split = split
            c.rebuild()
            table.reloadData()
            c.select(lines)
            #expect(c.text(rows: table.selectedRowIndexes) == "line 1")
        }
        #expect(c.side == .old)
    }

    /// Any part of the text, on one side, over titles and lines the side doesn't have.
    @Test(arguments: [false, true]) func partOfTheTextIsSelected(split: Bool) throws {
        let (c, scroll) = DiffStepsTests.coordinator(Self.hunks, split: split)
        let table = try #require(scroll.documentView as? NSTableView), m = c.metrics
        func at(_ row: Int, _ column: CGFloat) -> CGPoint { CGPoint(x: m.gutter + column * m.charWidth, y: table.rect(ofRow: row).midY) }
        c.press(row: 1, x: 100, extending: false)
        #expect(!c.pressText(at: CGPoint(x: 5, y: at(1, 0).y), clicks: 1, extending: false), "the line's number selects lines")
        #expect(c.pressText(at: at(1, 2.1), clicks: 1, extending: false))
        #expect(c.markedText == nil && !c.cursor)
        c.dragText(to: at(1, 4.1))
        #expect(c.markedText == "ne")
        c.dragText(to: at(3, 4.1))
        #expect(c.markedText == "ne 0\nline 1\nline")
        #expect(table.selectedRowIndexes == IndexSet(1...3))
        #expect(c.picked == [0: split ? [1, 2, 3] : [1, 2]], "the buttons take the lines it is in")
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        c.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification, object: table))
        #expect(c.markedText == nil, "lines selected otherwise replace it")
    }

    @Test func aDoubleClickBringsTheCursor() throws {
        let (c, scroll) = DiffStepsTests.coordinator(Self.hunks)
        let table = try #require(scroll.documentView as? NSTableView), m = c.metrics
        #expect(!c.moveCursor(.downArrow, []), "without a cursor the keys go from change to change")
        #expect(c.pressText(at: CGPoint(x: m.gutter + 1.2 * m.charWidth, y: table.rect(ofRow: 4).midY), clicks: 2, extending: false))
        #expect(c.markedText == "line" && c.cursor)
        #expect(c.moveCursor(.downArrow, []) && c.moveCursor(.downArrow, []))
        #expect(c.marked?.caret == TextPlace(key: .init(hunk: 1, line: 0), column: 4), "over the next hunk's title")
        #expect(c.moveCursor(.leftArrow, .shift) && c.markedText == "e")
        #expect(c.moveCursor(.leftArrow, [.shift, .command]) && c.markedText == "line")
        #expect(c.moveCursor(.leftArrow, []) && c.moveCursor(.leftArrow, []))
        #expect(c.marked?.caret == TextPlace(key: .init(hunk: 0, line: 4), column: 6), "on to the end of the line before")
        c.endCursor()
        #expect(c.marked == nil && !c.moveCursor(.downArrow, []))
    }

    @Test func wordsAreIdentifiers() {
        func word(_ text: String, _ at: Int) -> String { (text as NSString).substring(with: DiffTable.Coordinator.word(in: text as NSString, at: at)) }
        #expect(word("self.list_orders(x)", 8) == "list_orders")
        #expect(word("self.list_orders(x)", 16) == "list_orders", "behind its last letter")
        #expect(word("a  + b", 3) == "+")
        #expect(word("", 0) == "")
    }

    /// The buttons keep their titles in a narrow pane; the copy button becomes its icon.
    @Test func theCopyButtonGivesWay() throws {
        let view = HunkHeaderView(frame: NSRect(x: 0, y: 0, width: 900, height: 38))
        let buttons = [("Stage 4 Lines", {}), ("Discard 4 Lines", {})]
        func iconOnly() throws -> Bool {
            let stack = try #require(view.subviews.first as? NSStackView)
            return try #require(stack.arrangedSubviews.compactMap { $0 as? NSHostingView<CopyLines> }.first).rootView.iconOnly
        }
        view.configure(title: "Lines 1–9", buttons: buttons, copy: CopyLines(lines: 4, rows: [1, 2, 3, 4], side: nil) { "" })
        #expect(try !iconOnly())
        view.setFrameSize(NSSize(width: 300, height: 38))
        #expect(try iconOnly())
        view.configure(title: "Lines 1–9", buttons: buttons, copy: CopyLines(lines: 5, rows: [1, 2, 3, 4, 5], side: nil) { "" })
        #expect(try iconOnly())
        view.setFrameSize(NSSize(width: 900, height: 38))
        #expect(try !iconOnly())
    }

    /// The comment button is where a drag over the lines starts: only a click presses it.
    @Test func aDragFromTheCommentButtonSelectsLines() {
        final class Lines: NSTableView {
            var pressed = 0
            override func mouseDown(with event: NSEvent) { pressed += 1 }
        }
        final class Target: NSObject {
            var clicks = 0
            @objc func click() { clicks += 1 }
        }
        /// Hands out its own events. Waiting for real ones stops the main run loop, and with it, as a success, the whole test run.
        final class Scripted: NSWindow {
            var events: [NSEvent] = []
            override func nextEvent(matching mask: NSEvent.EventTypeMask) -> NSEvent? { events.isEmpty ? nil : events.removeFirst() }
            override func postEvent(_ event: NSEvent, atStart: Bool) { events.insert(event, at: atStart ? 0 : events.count) }
        }
        let window = Scripted(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let table = Lines(frame: NSRect(x: 0, y: 0, width: 200, height: 200)), target = Target()
        window.contentView?.addSubview(table)
        let button = LineButton(frame: NSRect(x: 20, y: 20, width: 20, height: 20))
        button.target = target
        button.action = #selector(Target.click)
        table.addSubview(button)
        let start = button.convert(NSPoint(x: 10, y: 10), to: nil)
        func event(_ type: NSEvent.EventType, _ dy: CGFloat, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: start.x, y: start.y + dy), modifierFlags: flags, timestamp: 0,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        window.postEvent(event(.leftMouseUp, 1), atStart: false)
        button.mouseDown(with: event(.leftMouseDown, 0))
        #expect(target.clicks == 1 && table.pressed == 0)
        window.postEvent(event(.leftMouseDragged, 30), atStart: false)
        button.mouseDown(with: event(.leftMouseDown, 0))
        #expect(target.clicks == 1 && table.pressed == 1)
        button.mouseDown(with: event(.leftMouseDown, 0, .shift))
        #expect(target.clicks == 1 && table.pressed == 2)
        #expect(window.events.count == 1, "the drag is handed on to the table")
    }
}

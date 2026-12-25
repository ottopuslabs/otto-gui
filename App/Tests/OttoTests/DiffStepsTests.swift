import AppKit
import OttoCore
import Testing
@testable import Otto

/// Stepping from change to change: a change is a run of changed rows, so it depends on the layout.
@MainActor struct DiffStepsTests {
    static func line(_ kind: LineKind, _ n: UInt32) -> DiffLine {
        DiffLine(kind: kind, oldLine: n, newLine: n, text: "line \(n)", noEol: false, crlf: false, spans: [])
    }

    /// A hunk of `kinds` in order; split rows pair each removed line with the added one after it, as the core does.
    static func hunk(_ kinds: [LineKind]) -> Hunk {
        let lines = kinds.enumerated().map { line($1, UInt32($0)) }
        var rows: [SplitRow] = []
        var removed: [UInt32] = [], added: [UInt32] = []
        func flush() {
            for i in 0..<max(removed.count, added.count) { rows.append(SplitRow(left: i < removed.count ? removed[i] : nil, right: i < added.count ? added[i] : nil)) }
            (removed, added) = ([], [])
        }
        for (i, kind) in kinds.enumerated() {
            switch kind {
            case .removed: removed.append(UInt32(i))
            case .added: added.append(UInt32(i))
            default: flush(); rows.append(SplitRow(left: UInt32(i), right: UInt32(i)))
            }
        }
        flush()
        return Hunk(header: "@@", lines: lines, split: rows)
    }

    /// Rows are 20 points; the pane shows `visible` of them.
    static func coordinator(_ hunks: [Hunk], split: Bool = false, visible: Int = 1000) -> (DiffTable.Coordinator, NSScrollView) {
        let c = DiffTable.Coordinator()
        c.diff = FileDiff(binary: false, truncated: false, hunks: hunks)
        c.split = split
        c.rebuild()
        let table = NSTableView(frame: .zero)
        table.headerView = nil
        table.addTableColumn(NSTableColumn(identifier: .init("diff")))
        table.dataSource = c
        table.delegate = c
        c.table = table
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: CGFloat(visible) * c.metrics.lineHeight))
        scroll.documentView = table
        table.reloadData()
        table.layoutSubtreeIfNeeded()
        return (c, scroll)
    }

    typealias K = LineKind
    static let hunks = [Self.hunk([.context, .removed, .removed, .added, .context, .context, .added, .context]), Self.hunk([.context, .removed, .context])]

    @Test func unifiedRunsAreGroupedPerHunk() {
        // header, then lines: removed, removed, added is one run; a hunk header ends a run.
        #expect(Self.coordinator(Self.hunks).0.changes == [2..<5, 7..<8, 11..<12])
    }

    @Test func splitPairsRemovedWithAdded() {
        #expect(Self.coordinator(Self.hunks, split: true).0.changes == [2..<4, 6..<7, 10..<11])
    }

    @Test func noChangesNoSteps() {
        let (c, _) = Self.coordinator([Self.hunk([.context, .context])])
        #expect(c.changes.isEmpty)
        #expect(!c.go(1) && !c.go(-1))
        c.enter(at: 0)
        #expect(c.current == nil)
        c.enter(at: c.changes.count - 1) // coming back to a file that was only renamed
        #expect(c.current == nil)
    }

    @Test(arguments: [false, true]) func stepsForwardThenBackAndStopsAtBothEnds(split: Bool) {
        let (c, _) = Self.coordinator(Self.hunks, split: split)
        c.enter(at: 0)
        #expect(c.current == 0)
        #expect(!c.go(-1) && c.current == 0)
        #expect(c.go(1) && c.current == 1)
        #expect(c.go(1) && c.current == 2)
        #expect(!c.go(1) && c.current == 2)
        #expect(c.go(-1) && c.current == 1)
        #expect(c.go(-1) && c.current == 0)
        #expect(!c.go(-1) && c.current == 0)
    }

    @Test func entersAtTheLastChange() {
        let (c, _) = Self.coordinator(Self.hunks)
        c.enter(at: c.changes.count - 1)
        #expect(c.current == 2)
        #expect(!c.go(1))
    }

    /// Scrolled away from the current change, a step goes on from what is on screen.
    @Test func continuesFromWhatIsOnScreen() {
        let far = Self.hunk([.removed] + Array(repeating: .context, count: 60) + [.added] + Array(repeating: .context, count: 60) + [.removed])
        let (c, scroll) = Self.coordinator([far], visible: 10)
        c.enter(at: 0)
        #expect(c.changes.count == 3)
        // Looking at the end of the file with the current change (the first) out of sight: on to the last one, not the second.
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 115 * c.metrics.lineHeight))
        #expect(c.go(1) && c.current == 2)
        // And from the top, the change there, not the one before the current.
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 0))
        #expect(c.go(-1) && c.current == 0)
    }

    @Test func withoutATableThereIsNothingToStepTo() {
        #expect(DiffSteps().go(1) == false)
    }
}

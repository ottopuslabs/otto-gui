import AppKit
import OttoCore
import SwiftUI

/// A file's diff: header bar (file, counts, Unified/Split, wrap, open) above a fast line table.
/// For working-tree files each hunk can be staged, unstaged or discarded, whole or by selected lines.
struct DiffView: View {
    let diff: FileDiff
    let path: String
    /// The working-tree row being shown; nil for a commit's diff (read-only).
    let row: ChangeRow?
    /// Tells files apart that share a path: the staged side, another commit.
    let id: String
    let steps: DiffSteps
    var openInEditor: (() -> Void)?
    let onHunk: (Hunk, [UInt32]?, HunkAction) -> Void
    var suggestions = Suggestions()

    /// "auto" picks Split when the pane is wide enough for two readable columns.
    @AppStorage("diffLayout") private var layout = "auto"
    @AppStorage("diffWrap") private var wrap = false
    var onFocus: () -> Void = {}
    /// Goes to the next (1) or previous (-1) change, on to the next or previous file at the end.
    let step: (Int) -> Void

    private var actions: [HunkAction] {
        guard let row, row.kind == .modified else { return [] }
        return row.staged ? [.unstage] : [.stage, .discard]
    }

    /// Counted once per diff: the closure of the GeometryReader below runs at every width of an animation.
    private struct Counts {
        var lines = 0, added = 0, removed = 0

        init(_ diff: FileDiff) {
            for hunk in diff.hunks {
                lines += hunk.lines.count
                for line in hunk.lines {
                    switch line.kind {
                    case .added: added += 1
                    case .removed: removed += 1
                    case .context: break
                    }
                }
            }
        }
    }

    var body: some View {
        let counts = Counts(diff)
        GeometryReader { geo in
            let split = isSplit(width: geo.size.width, counts)
            VStack(spacing: 0) {
                header(split: split, counts)
                Divider()
                // The table stays also without lines: it has the keyboard, and ↑ and ↓ go on to the next file.
                DiffTable(diff: diff, id: id, steps: steps, syntax: Syntax(path: path), actions: actions, split: split, wrap: wrap,
                          onHunk: onHunk, suggestions: suggestions, onFocus: onFocus, step: step)
                    .overlay {
                        if diff.binary {
                            ContentUnavailableView("Binary file", systemImage: "doc.zipper")
                        } else if diff.hunks.isEmpty {
                            ContentUnavailableView("No textual changes", systemImage: "doc")
                        }
                    }
            }
        }
        .background(Color(nsColor: .ottoPaper))
    }

    /// "auto" until a layout is picked: side by side when there is room for both sides. A new or deleted
    /// file has one side only, and two columns would leave one empty.
    private func isSplit(width: CGFloat, _ counts: Counts) -> Bool {
        guard layout == "auto" else { return layout == "split" }
        return width >= 980 && counts.added > 0 && counts.removed > 0
    }

    private func header(split: Bool, _ counts: Counts) -> some View {
        ViewThatFits(in: .horizontal) {
            header(split: split, counts, short: false)
            header(split: split, counts, short: true)
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .frame(height: 34)
    }

    /// `short`: the layouts as icons, which leaves the file's name more room.
    private func header(split: Bool, _ counts: Counts, short: Bool) -> some View {
        let url = URL(fileURLWithPath: path)
        let folder = url.deletingLastPathComponent().relativePath
        return HStack(spacing: 10) {
            // In a narrow window the folder gives way first, then the name.
            HStack(spacing: 6) {
                Text(url.lastPathComponent).fontWeight(.semibold).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                if folder != "." { FolderName(folder: folder) }
            }
            .layoutPriority(1)
            .help(path)
            HStack(spacing: 4) {
                Text("+\(counts.added)").foregroundStyle(.green)
                Text("−\(counts.removed)").foregroundStyle(.red)
            }
            .font(.callout.monospacedDigit())
            .fixedSize()
            if diff.truncated {
                Text("truncated").font(.caption).foregroundStyle(.secondary).fixedSize().help("Only the first \(counts.lines) lines are shown")
            }
            Spacer()
            ControlGroup {
                Button("Previous Change", systemImage: "chevron.up") { step(-1) }.help("Previous change, then the file before (⇧F7, ⌥⌘↑)")
                Button("Next Change", systemImage: "chevron.down") { step(1) }.help("Next change, then the next file (F7, ⌥⌘↓)")
            }
            .labelStyle(.iconOnly)
            .fixedSize()
            // Shows the layout in use, also while it is chosen automatically (Settings ▸ Layout).
            Picker("Layout", selection: Binding(get: { split }, set: { layout = $0 ? "split" : "unified" })) {
                if short {
                    // A colour on the icon itself lets the control turn it over on the chosen side's fill; the window's
                    // own text colour (see RepoView) would stay on it, dark on dark.
                    Image(systemName: "rectangle").foregroundStyle(Color.ottoText).accessibilityLabel("Unified").tag(false)
                    Image(systemName: "rectangle.split.2x1").foregroundStyle(Color.ottoText).accessibilityLabel("Split").tag(true)
                } else {
                    Text("Unified").tag(false)
                    Text("Split").tag(true)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("One column, or old and new side by side")
            Toggle(isOn: $wrap) { Image(systemName: "arrow.turn.down.left") }
                .toggleStyle(.button)
                .help("Wrap long lines")
            if let openInEditor {
                Button("Open in Editor", systemImage: "arrow.up.forward.app", action: openInEditor)
                    .labelStyle(.iconOnly)
                    .help("Open in your editor (Settings ▸ Editor, or per repository in your profile)")
            }
        }
    }
}

/// A file's folder beside its name: whole, without its start, or not at all where only a letter would fit.
struct FolderName: View {
    let folder: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(folder)
            Text(folder).truncationMode(.head).frame(idealWidth: 60, alignment: .leading)
            Color.clear.frame(width: 0, height: 0)
        }
        .foregroundStyle(QuietInk()).lineLimit(1)
        .frame(idealWidth: 0, alignment: .leading) // asks for no room of its own
    }
}

/// Connects the buttons and shortcuts that go from change to change with the table showing the diff.
@MainActor final class DiffSteps {
    fileprivate weak var table: DiffTable.Coordinator?
    /// The file being opened by a step, and the end to start from: its first change (1) or last (-1).
    var entering: (id: String, direction: Int)?

    /// A conflicted file's view steps from conflict to conflict instead.
    var conflict: ((Int) -> Bool)?

    /// False when the file has no further change that way.
    func go(_ direction: Int) -> Bool { conflict?(direction) ?? table?.go(direction) ?? false }

    /// ↑ and ↓ go on from the diff, also after a click on the buttons.
    func takeFocus() { table?.takeFocus() }
}

/// F7 and ⌥⌘↓ step on, ⇧F7 and ⌥⌘↑ back. As a view of its own because SwiftUI's shortcuts don't tell
/// F7 and ⇧F7 apart: of two buttons the same one gets both.
struct StepKeys: NSViewRepresentable {
    let step: (Int) -> Void

    func makeNSView(context: Context) -> Keys { Keys() }
    func updateNSView(_ view: Keys, context: Context) { view.step = step }

    final class Keys: NSView {
        var step: ((Int) -> Void)?

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let direction: Int
            switch (event.specialKey, event.modifierFlags.intersection([.command, .option, .shift, .control])) {
            case (.f7, []), (.downArrow, [.command, .option]): direction = 1
            case (.f7, .shift), (.upArrow, [.command, .option]): direction = -1
            default: return super.performKeyEquivalent(with: event)
            }
            step?(direction)
            return true
        }
    }
}

/// NSTableView with fixed-height (or computed, when wrapping) rows: smooth with 20 000 lines,
/// where a SwiftUI stack stutters. Lines are drawn directly; drag to select text, or lines beside it, ⌘C to copy.
struct DiffTable: NSViewRepresentable {
    let diff: FileDiff
    let id: String
    let steps: DiffSteps
    let syntax: Syntax
    let actions: [HunkAction]
    let split: Bool
    let wrap: Bool
    let onHunk: (Hunk, [UInt32]?, HunkAction) -> Void
    var suggestions = Suggestions()
    var onFocus: () -> Void = {}
    let step: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = FocusTable()
        table.headerView = nil
        table.style = .plain
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none // lines draw their own selection over the +/- tint
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.backgroundColor = .clear // the paper is behind it: painted here too, it would be filled again at every size
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let column = NSTableColumn(identifier: .init("diff"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        context.coordinator.table = table

        let scroll = DiffScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.onHorizontal = { [weak coordinator = context.coordinator] dx in coordinator?.shift(by: dx) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.onHunk = onHunk
        c.syntax = syntax
        (c.table as? FocusTable)?.onFocus = onFocus
        (c.table as? FocusTable)?.onStep = step
        c.onSuggestion = suggestions.act
        c.onReply = suggestions.reply
        c.model = suggestions.model
        c.onComment = suggestions.comment
        (c.table as? FocusTable)?.copyText = { [weak c] in c?.text(rows: $0, at: $1) }
        (c.table as? FocusTable)?.onPress = { [weak c] in c?.press(row: $0, x: $1, extending: $2) }
        (c.table as? FocusTable)?.commentPlace = suggestions.comment == nil ? nil : { [weak c] in c?.commentPlace(row: $0, x: $1) }
        (c.table as? FocusTable)?.text = c
        steps.table = c
        defer { c.reveal(suggestions.revealed) }
        guard c.id != id || c.suggestions != suggestions.items || c.threads != suggestions.threads || c.diff != diff || c.split != split || c.wrap != wrap || c.actions != actions, let table = c.table else { return }
        let newFile = c.id != id
        // Comments that arrive, and the other layout, leave the lines selected.
        let kept = newFile || c.diff != diff ? [] : c.selectedLines()
        if newFile || c.diff != diff || c.split != split { c.clearText() }
        (c.id, c.diff, c.split, c.wrap, c.actions, c.suggestions) = (id, diff, split, wrap, actions, suggestions.items)
        c.threads = suggestions.threads
        c.rebuild()
        // The table always fits the pane: sideways scrolling moves only the code (see shift(by:)),
        // so the line numbers stay put and both sides of a split move together.
        c.offset = 0
        table.tableColumns[0].minWidth = 200
        table.tableColumns[0].width = max(table.tableColumns[0].minWidth, scroll.contentSize.width)
        c.marking = true // a reload drops the selected rows for a moment
        table.reloadData()
        c.marking = false
        c.select(kept)
        if newFile {
            let backwards = steps.entering.map { $0.id == id && $0.direction < 0 } ?? false
            steps.entering = nil
            c.enter(at: backwards ? c.changes.count - 1 : 0)
        } else {
            // The same file with a part staged or edited: stay at the change that is now in its place.
            c.current = c.current.flatMap { c.changes.isEmpty ? nil : min($0, c.changes.count - 1) }
        }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        enum Item {
            case header(Int), line(Int, Int), pair(Int, SplitRow), note(String)
            /// A suggestion under its line, or above everything when its line isn't there.
            case suggestion(ReviewItem, placed: Bool), thread(PullRequestThread, placed: Bool)

            /// Of a card, which is under a line and none itself.
            var card: (id: AnyHashable, placed: Bool)? {
                switch self {
                case let .suggestion(s, placed): (s.id, placed)
                case let .thread(t, placed): (t.id, placed)
                default: nil
                }
            }
        }

        var id = ""
        var diff: FileDiff?
        /// Rows of each run of changed lines, and the run the reader is at.
        private(set) var changes: [Range<Int>] = []
        var current: Int? { didSet { if current != oldValue { mark() } } }
        var syntax = Syntax.plain
        var split = false
        var wrap = false
        var actions: [HunkAction] = []
        var onHunk: (Hunk, [UInt32]?, HunkAction) -> Void = { _, _, _ in }
        var suggestions: [ReviewItem] = []
        var onSuggestion: (ReviewItem, SuggestionAction) -> Void = { _, _ in }
        var threads: [PullRequestThread] = []
        weak var model: RepoModel?
        var onReply: (PullRequestThread) -> Void = { _ in }
        var onComment: ((DiffLine) -> Void)?
        private var revealed: AnyHashable?
        /// Heights of the cards at `cardWidth`.
        private var cardHeights: [AnyHashable: CGFloat] = [:]
        private var cardWidth: CGFloat = 0
        weak var table: NSTableView?
        private(set) var items: [Item] = []
        private(set) var metrics = DiffMetrics(digits: 3)
        /// Widest line's text in points.
        private var textWidth: CGFloat = 0
        /// How far the code is scrolled sideways.
        var offset: CGFloat = 0
        /// Side by side, the side whose lines are selected: the one the mouse was pressed on. Nil before that.
        private(set) var side: Side?
        /// Text selected within the lines, on `side`; the rows it is in are selected too. See DiffText.swift.
        var marked: MarkedText?
        /// A cursor is at its caret, and the arrow keys move it.
        var cursor = false
        /// Where ↑ and ↓ keep the cursor across shorter lines.
        var goal: CGFloat?
        /// The rows are being selected for `marked`; any other change of theirs ends it.
        var marking = false
        enum Side { case old, new }
        /// Selected changed lines per hunk: what the buttons act on.
        private(set) var picked: [Int: Set<UInt32>] = [:]
        /// The hunk where the selection starts, which has the button to copy it, and its number of lines.
        private(set) var copying: (hunk: Int, lines: Int)?

        func rebuild() {
            guard let diff else { return }
            items = []
            picked = [:]
            copying = nil
            cardHeights = [:]
            // Not for every diff: this hands all its lines to the core.
            let places = suggestions.isEmpty ? [] : placeComments(diff: diff, comments: suggestions.map(\.comment))
            var under: [CommentPlace: [Item]] = [:]
            for (s, place) in zip(suggestions, places) {
                if let place { under[place, default: []].append(.suggestion(s, placed: true)) } else { items.append(.suggestion(s, placed: false)) }
            }
            for (t, place) in zip(threads, threads.isEmpty ? [] : placeThreads(diff: diff, threads: threads)) {
                if let place { under[place, default: []].append(.thread(t, placed: true)) } else { items.append(.thread(t, placed: false)) }
            }
            func cards(_ h: Int, _ i: UInt32?) -> [Item] {
                guard !under.isEmpty, let i else { return [] }
                return under[CommentPlace(hunk: UInt32(h), line: i)] ?? []
            }
            var longest = 0, biggest: UInt32 = 0
            for (h, hunk) in diff.hunks.enumerated() {
                items.append(.header(h))
                if split {
                    for r in hunk.split { items += [.pair(h, r)] + cards(h, r.left) + (r.right == r.left ? [] : cards(h, r.right)) }
                } else {
                    for i in hunk.lines.indices { items += [.line(h, i)] + cards(h, UInt32(i)) }
                }
                for l in hunk.lines {
                    longest = max(longest, DiffMetrics.columns(l))
                    biggest = max(biggest, l.oldLine ?? 0, l.newLine ?? 0)
                }
            }
            if diff.truncated { items.append(.note(String(localized: "Diff truncated: the file has too many changed lines to show."))) }
            changes = []
            for (row, item) in items.enumerated() {
                // A card doesn't cut the change it is in: to the reader that is still one.
                if item.card?.placed == true, changes.last?.upperBound == row {} else if !isChange(item) { continue }
                if let last = changes.last, last.upperBound == row { changes[changes.count - 1] = last.lowerBound..<(row + 1) }
                else { changes.append(row..<(row + 1)) }
            }
            metrics = DiffMetrics(digits: max(3, String(biggest).count))
            textWidth = CGFloat(longest) * metrics.charWidth + 24
        }

        private func isChange(_ item: Item) -> Bool {
            guard let diff else { return false }
            switch item {
            case let .line(h, i): return diff.hunks[h].lines[i].kind != .context
            case let .pair(h, r): return [r.left, r.right].contains { $0.map { diff.hunks[h].lines[Int($0)].kind != .context } ?? false }
            default: return false
            }
        }

        /// What a comment started at this point is on, and where its button has room: after the line number.
        func commentPlace(row: Int, x: CGFloat) -> (x: CGFloat, run: () -> Void)? {
            guard let diff, let onComment, items.indices.contains(row) else { return nil }
            switch items[row] {
            case let .line(h, i): return (metrics.numberWidth, { onComment(diff.hunks[h].lines[i]) })
            case let .pair(h, r):
                let half = ((table?.bounds.width ?? 0) / 2).rounded(), right = x >= half
                guard let i = right ? r.right : r.left else { return nil }
                return ((right ? half : 0) + metrics.numberWidth, { onComment(diff.hunks[h].lines[Int(i)]) })
            default: return nil
            }
        }

        /// Opens a file at one of its changes.
        func enter(at change: Int) {
            guard let table else { return }
            current = changes.isEmpty ? nil : change
            table.layoutSubtreeIfNeeded()
            if change <= 0 { table.scrollRowToVisible(0) } else { show(change) } // the first one with the lines above it; -1 without any
        }

        func takeFocus() { table?.window?.makeFirstResponder(table) }

        func go(_ direction: Int) -> Bool {
            endCursor()
            guard let table, !changes.isEmpty else { return false }
            let seen = table.rows(in: table.visibleRect), visible = seen.location..<NSMaxRange(seen)
            let next: Int?
            if let current, changes[current].overlaps(visible) {
                next = current + direction
            } else { // scrolled away: go on from what is on screen
                next = direction > 0 ? changes.firstIndex { $0.lowerBound >= visible.lowerBound } : changes.lastIndex { $0.upperBound <= visible.upperBound }
            }
            guard let next, changes.indices.contains(next) else { return false }
            current = next
            show(next)
            return true
        }

        /// Goes to a card, once: afterwards the reader scrolls as they like.
        func reveal(_ id: AnyHashable?) {
            guard id != revealed else { return }
            guard let id else { revealed = nil; return }
            let row = items.firstIndex { $0.card?.id == id }
            guard let row else { return } // in a file whose diff is still being read
            revealed = id
            table?.layoutSubtreeIfNeeded()
            show(rows: max(0, row - 1)..<(row + 1))
        }

        /// Scrolls a change to the upper third, unless all of it is on screen.
        private func show(_ change: Int) { show(rows: changes[change]) }

        private func show(rows: Range<Int>) {
            guard let table, let scroll = table.enclosingScrollView else { return }
            let rect = table.rect(ofRow: rows.lowerBound).union(table.rect(ofRow: rows.upperBound - 1))
            let view = scroll.contentView.bounds
            guard !view.contains(CGRect(x: view.minX, y: rect.minY, width: 1, height: rect.height)) else { return }
            let top = min(max(0, rect.minY - view.height / 3), max(0, table.bounds.height - view.height))
            NSAnimationContext.runAnimationGroup { context in
                context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.15
                scroll.contentView.animator().setBoundsOrigin(NSPoint(x: view.minX, y: top))
            }
            scroll.reflectScrolledClipView(scroll.contentView)
        }

        private func isCurrent(_ row: Int) -> Bool { current.map { changes.indices.contains($0) && changes[$0].contains(row) } ?? false }

        private func mark() {
            guard let table else { return }
            let visible = table.rows(in: table.visibleRect)
            for row in visible.location..<NSMaxRange(visible) {
                (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? DiffLineView)?.current = isCurrent(row)
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { items.count }

        /// Horizontal scroll (trackpad, or ⇧ + wheel): moves the code in every visible line.
        func shift(by dx: CGFloat) {
            guard !wrap, let table else { return }
            let width = table.bounds.width
            let visible = split ? width / 2 - metrics.gutter - 6 : width - metrics.gutter - 6
            let next = min(max(offset - dx, 0), max(0, textWidth - visible))
            guard next != offset else { return }
            offset = next
            let rows = table.rows(in: table.visibleRect)
            for row in rows.location..<(rows.location + rows.length) {
                if let view = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? DiffLineView {
                    view.offset = offset
                }
            }
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard let diff else { return metrics.lineHeight }
            switch items[row] {
            case .header: return 38
            case .note: return 28
            case .suggestion, .thread:
                guard let (id, _) = items[row].card else { return 0 }
                let width = tableView.tableColumns.first?.width ?? 600
                if width != cardWidth { (cardWidth, cardHeights) = (width, [:]) }
                if let known = cardHeights[id] { return known }
                let height = NSHostingController(rootView: card(items[row])).sizeThatFits(in: CGSize(width: width, height: 10_000)).height.rounded(.up)
                cardHeights[id] = height
                return height
            case let .line(h, i):
                guard wrap else { return metrics.lineHeight }
                let width = (tableView.tableColumns.first?.width ?? 600) - metrics.gutter - 12
                return metrics.height(diff.hunks[h].lines[i], width: width)
            case let .pair(h, r):
                guard wrap else { return metrics.lineHeight }
                let width = (tableView.tableColumns.first?.width ?? 600) / 2 - metrics.gutter - 12
                let lines = diff.hunks[h].lines
                return max(r.left.map { metrics.height(lines[Int($0)], width: width) } ?? 0,
                           r.right.map { metrics.height(lines[Int($0)], width: width) } ?? 0)
            }
        }

        func tableViewColumnDidResize(_ notification: Notification) {
            guard wrap || !suggestions.isEmpty || !threads.isEmpty, let table else { return }
            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0
            let cards = items.indices.filter { items[$0].card != nil }
            table.noteHeightOfRows(withIndexesChanged: wrap ? IndexSet(0..<items.count) : IndexSet(cards))
            NSAnimationContext.endGrouping()
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            switch items[row] {
            case .line, .pair: true
            default: false
            }
        }

        /// Selecting starts at this point. `extending` (⇧ or ⌘) stays on the side of what is selected already.
        func press(row: Int, x: CGFloat, extending: Bool) {
            guard !extending || side == nil || table?.selectedRowIndexes.isEmpty != false else { return }
            guard let new = sideAt(row: row, x: x), new != side else { return }
            side = new
            marked = nil // was on the other one
            // A click on the other side of a line that is selected already doesn't change which rows are.
            if let table, !table.selectedRowIndexes.isEmpty { selectionChanged() }
        }

        /// The side of a pair at x, or its other one where that is empty.
        private func sideAt(row: Int, x: CGFloat) -> Side? {
            guard items.indices.contains(row), case let .pair(_, r) = items[row] else { return nil }
            if x >= ((table?.bounds.width ?? 0) / 2).rounded() { return r.right == nil ? .old : .new }
            return r.left == nil ? .new : .old
        }

        /// The line a row gives when it is copied. A pair gives the chosen side, which can be empty; before one is
        /// chosen its new side, or the old one when there is no other.
        func line(row: Int, side: Side?) -> LineKey? {
            guard items.indices.contains(row) else { return nil }
            switch items[row] {
            case let .line(h, i): return LineKey(hunk: h, line: UInt32(i))
            case let .pair(h, r):
                let i = switch side {
                case .old: r.left
                case .new: r.right
                case nil: r.right ?? r.left
                }
                return i.map { LineKey(hunk: h, line: $0) }
            default: return nil
            }
        }

        struct LineKey: Hashable, Comparable {
            let hunk: Int, line: UInt32
            static func < (a: Self, b: Self) -> Bool { (a.hunk, a.line) < (b.hunk, b.line) }
        }

        func selectedLines() -> Set<LineKey> {
            Set((table?.selectedRowIndexes ?? []).compactMap { line(row: $0, side: side) })
        }

        /// Selects the rows these lines are in now, and nothing else.
        func select(_ lines: Set<LineKey>) {
            guard let table else { return }
            if lines.isEmpty || !split { side = nil }
            if split, side == nil, let diff { // from one column: the side these lines are on, if it is only one
                let kinds = Set(lines.map { diff.hunks[$0.hunk].lines[Int($0.line)].kind })
                side = switch (kinds.contains(.removed), kinds.contains(.added)) {
                case (true, false): .old
                case (false, true): .new
                default: nil
                }
            }
            let rows = lines.isEmpty ? [] : items.indices.filter { row in
                switch items[row] {
                case let .line(h, i): lines.contains(LineKey(hunk: h, line: UInt32(i)))
                case let .pair(h, r): [r.left, r.right].contains { $0.map { lines.contains(LineKey(hunk: h, line: $0)) } ?? false }
                default: false
                }
            }
            marking = true
            table.selectRowIndexes(IndexSet(rows), byExtendingSelection: false)
            marking = false
            selectionChanged() // `picked` is empty after a rebuild
        }

        /// The code of the lines in these rows, without numbers and signs. Side by side that of the selected side, or
        /// of the side at `x`. Nil when no row has a line there.
        func text(rows: IndexSet, at x: CGFloat? = nil) -> String? {
            guard let diff else { return nil }
            let side = x.flatMap { x in rows.first.flatMap { sideAt(row: $0, x: x) } } ?? self.side
            let lines = rows.compactMap { line(row: $0, side: side) }.map { diff.hunks[$0.hunk].lines[Int($0.line)].text }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }

        private func show(selectionIn view: DiffLineView, _ row: Int) {
            view.mark = mark(row: row)
            // Under selected text the lines are only a hint of what the buttons take, and nothing without buttons.
            let quiet = marked.map { !$0.isEmpty } ?? false || cursor
            view.strength = quiet ? 0.1 : 0.3
            view.selection = quiet && actions.isEmpty ? .none : selection(row: row)
        }

        /// How a row shows that it is selected.
        private func selection(row: Int) -> DiffLineView.Selection {
            guard let table, table.isRowSelected(row) else { return .none }
            guard case let .pair(_, r) = items[row] else { return .all }
            let side = side ?? (r.right == nil ? .old : .new) // what is copied before a side is chosen
            // The buttons still act on both sides of a change.
            return side == .old ? .old(other: !actions.isEmpty) : .new(other: !actions.isEmpty)
        }

        /// While dragging, which otherwise shows nothing until the button is up.
        func tableViewSelectionIsChanging(_ notification: Notification) { tableViewSelectionDidChange(notification) }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !marking else { return }
            (marked, cursor) = (nil, false)
            selectionChanged()
        }

        func selectionChanged() {
            guard let table, let diff else { return }
            picked = [:]
            for row in table.selectedRowIndexes {
                switch items[row] {
                case let .line(h, i) where diff.hunks[h].lines[i].kind != .context: picked[h, default: []].insert(UInt32(i))
                case let .pair(h, r):
                    for i in [r.left, r.right].compactMap({ $0 }) where diff.hunks[h].lines[Int(i)].kind != .context {
                        picked[h, default: []].insert(i)
                    }
                default: break
                }
            }
            let copied = table.selectedRowIndexes.filter { line(row: $0, side: side) != nil }
            copying = copied.first.flatMap { line(row: $0, side: side) }.map { ($0.hunk, copied.count) }
            // Repaint what is on screen: selection tint on lines, "Stage N Lines" on hunk headers.
            let visible = table.rows(in: table.visibleRect)
            for row in visible.location..<(visible.location + visible.length) {
                switch table.view(atColumn: 0, row: row, makeIfNecessary: false) {
                case let view as DiffLineView: show(selectionIn: view, row)
                case let view as HunkHeaderView: if case let .header(h) = items[row] { configure(view, h) }
                default: break
                }
            }
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let diff else { return nil }
            switch items[row] {
            case let .header(h):
                let view = tableView.makeView(withIdentifier: HunkHeaderView.id, owner: nil) as? HunkHeaderView ?? HunkHeaderView()
                configure(view, h)
                return view
            case let .note(text):
                let field = NSTextField(labelWithString: text)
                field.textColor = .secondaryLabelColor
                return field
            case .suggestion, .thread:
                let view = NSHostingView(rootView: card(items[row]))
                view.sizingOptions = [] // the row has the size
                return view
            case let .line(h, i):
                return line(tableView, row) { $0.content = .unified(diff.hunks[h].lines[i]) }
            case let .pair(h, r):
                let lines = diff.hunks[h].lines
                return line(tableView, row) { $0.content = .split(r.left.map { lines[Int($0)] }, r.right.map { lines[Int($0)] }) }
            }
        }

        @ViewBuilder private func card(_ item: Item) -> some View {
            switch item {
            case let .suggestion(s, placed):
                SuggestionCard(item: s, placed: placed) { [weak self] in self?.onSuggestion(s, $0) }
            case let .thread(t, placed):
                ThreadCard(thread: t, placed: placed, model: model) { [weak self] in self?.onReply(t) }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            default: EmptyView()
            }
        }

        private func line(_ tableView: NSTableView, _ row: Int, _ fill: (DiffLineView) -> Void) -> DiffLineView {
            let view = tableView.makeView(withIdentifier: DiffLineView.id, owner: nil) as? DiffLineView ?? DiffLineView()
            view.metrics = metrics
            view.syntax = syntax
            view.wrap = wrap
            view.offset = wrap ? 0 : offset
            fill(view)
            show(selectionIn: view, row)
            view.current = isCurrent(row)
            return view
        }

        /// "@@ -9,10 +9,19 @@ struct Island: View {" → "Lines 9–27   struct Island: View {".
        private static func title(_ hunk: Hunk) -> String {
            let numbers = hunk.lines.compactMap(\.newLine)
            let lines = numbers.isEmpty ? hunk.lines.compactMap(\.oldLine) : numbers // a deleted file has old lines only
            let place = lines.first.map { $0 == lines.last! ? String(localized: "Line \($0)") : String(localized: "Lines \($0)–\(lines.last!)") } ?? ""
            let context = hunk.header.components(separatedBy: "@@").dropFirst(2).joined(separator: "@@").trimmingCharacters(in: .whitespaces)
            return context.isEmpty ? place : "\(place)   \(context)"
        }

        private func configure(_ view: HunkHeaderView, _ h: Int) {
            guard let diff else { return }
            let hunk = diff.hunks[h]
            let lines = picked[h].map { Array($0).sorted() }
            let buttons = actions.map { action -> (String, () -> Void) in
                // One string per verb and noun: the order of words differs between languages.
                let title: String
                if let n = lines?.count {
                    switch action {
                    case .stage: title = String(localized: "Stage \(n) Lines")
                    case .unstage: title = String(localized: "Unstage \(n) Lines")
                    case .discard: title = String(localized: "Discard \(n) Lines")
                    }
                } else {
                    switch action {
                    case .stage: title = String(localized: "Stage Hunk")
                    case .unstage: title = String(localized: "Unstage Hunk")
                    case .discard: title = String(localized: "Discard Hunk")
                    }
                }
                return (title, { [weak self] in self?.onHunk(hunk, lines, action) })
            }
            let copy = copying.flatMap { $0.hunk != h ? nil : CopyLines(lines: $0.lines, rows: table?.selectedRowIndexes ?? [], side: side) { [weak self] in
                self.flatMap { $0.text(rows: $0.table?.selectedRowIndexes ?? []) } ?? ""
            } }
            view.configure(title: Self.title(hunk), buttons: buttons, copy: copy)
        }
    }
}

/// Font and sizes shared by every row; monospaced, so widths and wrapped heights are arithmetic.
struct DiffMetrics {
    static let textFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    static let rowHeight: CGFloat = 21
    let font = Self.textFont
    let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    let charWidth: CGFloat
    let lineHeight = Self.rowHeight
    /// Space above the glyphs that centres one text line in `lineHeight`.
    let inset: CGFloat
    let numberWidth: CGFloat
    /// One line number and the +/- marker. A removed line shows its old number, every other its new one.
    var gutter: CGFloat { numberWidth + 3 * charWidth }

    init(digits: Int) {
        (charWidth, inset) = Self.measured
        numberWidth = CGFloat(digits) * charWidth + 14
    }

    /// Measured once: every line view makes metrics of its own, and a layout manager is not cheap.
    private static let measured: (charWidth: CGFloat, inset: CGFloat) = {
        (("M" as NSString).size(withAttributes: [.font: textFont]).width,
         ((rowHeight - NSLayoutManager().defaultLineHeight(for: textFont)) / 2).rounded())
    }()

    /// Display columns: a tab counts as 4.
    static func columns(_ l: DiffLine) -> Int {
        l.text.count + 3 * l.text.reduce(0) { $0 + ($1 == "\t" ? 1 : 0) } + (l.noEol ? 4 : 0)
    }

    func paragraph(wrap: Bool) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = wrap ? .byCharWrapping : .byClipping
        p.tabStops = []
        p.defaultTabInterval = 4 * charWidth
        p.lineSpacing = 2 * inset // wrapped lines keep the row rhythm
        return p
    }

    func height(_ l: DiffLine, width: CGFloat) -> CGFloat {
        let perLine = max(1, Int(width / charWidth))
        return CGFloat(max(1, (Self.columns(l) + perLine - 1) / perLine)) * lineHeight
    }
}

/// One unified line or one side-by-side pair, drawn with Core Text. What is drawn is wider than what shows,
/// in steps: while the pane changes its width, frame by frame in an animation, the row only cuts it off
/// somewhere else and nothing is drawn again. Text that wraps depends on the exact width.
final class DiffLineView: NSView {
    static let id = NSUserInterfaceItemIdentifier("line")
    enum Content { case unified(DiffLine), split(DiffLine?, DiffLine?) }

    var content: Content = .split(nil, nil) { didSet { redraw(); needsLayout = true } }
    var metrics = DiffMetrics(digits: 3) { didSet { redraw() } }
    var syntax = Syntax.plain { didSet { if syntax != oldValue { redraw() } } }
    var wrap = false { didSet { if wrap != oldValue { redraw(); needsLayout = true } } }
    var selection = Selection.none { didSet { if selection != oldValue { redraw() } } }
    var strength: CGFloat = 0.3 { didSet { if strength != oldValue { redraw() } } }
    /// Selected text and the cursor, on the new side of a pair or else the first one.
    struct Mark: Equatable { var new: Bool, range: NSRange?, goesOn: Bool, caret: Int? }
    var mark: Mark? { didSet { if mark != oldValue { redraw() } } }
    /// One side of a pair, and whether its other side is meant too by the buttons above.
    enum Selection: Equatable { case none, all, old(other: Bool), new(other: Bool) }
    /// Part of the change the reader is at.
    var current = false { didSet { if current != oldValue { redraw() } } }
    var offset: CGFloat = 0 { didSet { if offset != oldValue { redraw() } } }

    /// All of a unified line, or the old side of a pair in `half`, which ends it where the new side starts.
    private let first = Canvas(), second = Canvas()
    private let half = NSView()

    /// Draws when told to and when its own size changes, which is rarely.
    private final class Canvas: NSView {
        var paint: ((NSRect) -> Void)?
        override var isFlipped: Bool { true }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layerContentsRedrawPolicy = .onSetNeedsDisplay
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        override func setFrameSize(_ size: NSSize) {
            if size != frame.size { needsDisplay = true }
            super.setFrameSize(size)
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay = true
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) { paint?(bounds) }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.id
        clipsToBounds = true
        half.clipsToBounds = true
        half.addSubview(first)
        addSubview(half)
        addSubview(second)
        first.paint = { [weak self] in self?.paintFirst($0) }
        second.paint = { [weak self] in self?.paintSecond($0) }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    /// The mouse is the row's: what it is made of takes no clicks.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    private func redraw() {
        first.needsDisplay = true
        second.needsDisplay = true
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        place()
    }

    override func layout() {
        super.layout()
        place()
    }

    /// The width that is drawn for one that shows.
    static func drawn(_ width: CGFloat, wrap: Bool) -> CGFloat { wrap ? width : (width / 256).rounded(.up) * 256 }

    private func place() {
        let (w, h) = (bounds.width, bounds.height)
        guard case .split = content else {
            half.frame = bounds
            first.frame = NSRect(x: 0, y: 0, width: Self.drawn(w, wrap: wrap), height: h)
            second.isHidden = true
            return
        }
        let x = (w / 2).rounded()
        half.frame = NSRect(x: 0, y: 0, width: x, height: h)
        first.frame = NSRect(x: 0, y: 0, width: Self.drawn(x, wrap: wrap), height: h)
        second.frame = NSRect(x: x, y: 0, width: Self.drawn(w - x, wrap: wrap), height: h)
        second.isHidden = false
    }

    private func paintFirst(_ rect: NSRect) {
        switch content {
        case let .unified(line): draw(line, in: rect, number: line.kind == .removed ? line.oldLine : line.newLine, selected: selection == .none ? 0 : strength, mark: mark)
        case let .split(left, _):
            let selected: CGFloat = switch selection {
            case .all, .old: strength
            case .new(other: true) where left?.kind == .removed: strength * 0.4
            default: 0
            }
            side(left, in: rect, number: left?.oldLine, selected: selected, mark: mark?.new == false ? mark : nil)
        }
        if current {
            NSColor.ottoAccent.setFill()
            NSRect(x: 0, y: 0, width: 3, height: rect.height).fill()
        }
    }

    private func paintSecond(_ rect: NSRect) {
        guard case let .split(_, right) = content else { return }
        let selected: CGFloat = switch selection {
        case .all, .new: strength
        case .old(other: true) where right?.kind == .added: strength * 0.4
        default: 0
        }
        side(right, in: rect, number: right?.newLine, selected: selected, mark: mark?.new == true ? mark : nil)
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: 1, height: rect.height).fill()
    }

    private func side(_ line: DiffLine?, in rect: NSRect, number: UInt32?, selected: CGFloat, mark: Mark?) {
        if let line {
            draw(line, in: rect, number: number, selected: selected, mark: mark)
        } else {
            NSColor.labelColor.withAlphaComponent(0.03).setFill()
            rect.fill()
        }
    }

    /// `selected`: how strong the selection's colour is, 0 without one.
    private func draw(_ line: DiffLine, in rect: NSRect, number: UInt32?, selected: CGFloat, mark: Mark?) {
        let tint: NSColor? = switch line.kind {
        case .added: .systemGreen
        case .removed: .systemRed
        case .context: nil
        }
        if let tint, selected < 0.2 { // a hint leaves the line its colour
            tint.withAlphaComponent(0.15).setFill()
            rect.fill()
        }
        if selected > 0 {
            NSColor.ottoAccent.withAlphaComponent(selected).setFill()
            rect.fill(using: .sourceOver)
        }

        let m = metrics
        let quiet = tint?.blended(withFraction: 0.25, of: .labelColor) ?? NSColor.tertiaryLabelColor
        if let number {
            let attrs: [NSAttributedString.Key: Any] = [.font: m.numberFont, .foregroundColor: quiet]
            let s = String(number) as NSString
            let size = s.size(withAttributes: attrs)
            s.draw(at: NSPoint(x: rect.minX + m.numberWidth - size.width, y: rect.minY + ((m.lineHeight - size.height) / 2).rounded()),
                   withAttributes: attrs)
        }
        if line.kind != .context {
            ((line.kind == .added ? "+" : "−") as NSString)
                .draw(at: NSPoint(x: rect.minX + m.numberWidth + m.charWidth, y: rect.minY + m.inset),
                      withAttributes: [.font: m.font, .foregroundColor: quiet])
        }
        let x = rect.minX + m.gutter

        let text = NSMutableAttributedString(string: line.text, attributes: [
            .font: m.font,
            .foregroundColor: NSColor.ottoText,
            .paragraphStyle: m.paragraph(wrap: wrap),
        ])
        syntax.color(text, line: line.text)
        // Marks the words that changed; on a line that is new almost throughout they would only add noise.
        let marked = line.spans.reduce(0) { $0 + Int($1.len) }
        if let tint, marked * 10 < line.text.trimmingCharacters(in: .whitespaces).utf8.count * 6 {
            for span in line.spans {
                if let range = Self.range(of: span, in: line.text) {
                    text.addAttribute(.backgroundColor, value: tint.withAlphaComponent(0.36), range: range)
                }
            }
        }
        if let mark, let range = mark.range {
            let color = NSColor.ottoAccent.withAlphaComponent(0.25)
            text.addAttribute(.backgroundColor, value: color, range: range)
            // The line's end is selected too; this also shows on an empty line.
            if mark.goesOn { text.append(.init(string: " ", attributes: [.font: m.font, .backgroundColor: color, .paragraphStyle: m.paragraph(wrap: wrap)])) }
        }
        if line.noEol {
            text.append(.init(string: " ⏎̸", attributes: [.font: m.font, .foregroundColor: NSColor.tertiaryLabelColor]))
        }
        // usesLineFragmentOrigin: the rect's top is the top of the text. Without it the origin is the
        // baseline and every line is drawn half a line too high, cut off by the row above.
        let textRect = wrap
            ? NSRect(x: x, y: rect.minY + m.inset, width: max(10, rect.maxX - x - 6), height: rect.height - m.inset)
            : NSRect(x: x - offset, y: rect.minY + m.inset, width: 100_000, height: rect.height - m.inset)
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: x, y: rect.minY, width: max(0, rect.maxX - x), height: rect.height).clip() // keep the gutter clear
        text.draw(with: textRect, options: [.usesLineFragmentOrigin])
        if let caret = mark?.caret {
            let at = TextLayout(line.text, metrics: m, width: textRect.width, wrap: wrap).caret(caret)
            NSColor.ottoText.setFill()
            NSRect(x: max(x, textRect.minX + at.minX - 1), y: rect.minY + at.minY + 2, width: 2, height: m.lineHeight - 4).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Core gives byte offsets into the UTF-8 text; AppKit wants UTF-16 ranges.
    static func range(of span: Span, in text: String) -> NSRange? {
        let utf8 = text.utf8
        let start = Int(span.start), end = Int(span.start + span.len)
        guard end <= utf8.count,
              let a = utf8.index(utf8.startIndex, offsetBy: start, limitedBy: utf8.endIndex),
              let b = utf8.index(utf8.startIndex, offsetBy: end, limitedBy: utf8.endIndex) else { return nil }
        return NSRange(a..<b, in: text)
    }
}

/// "@@ -a,b +c,d @@ context" with the hunk's action buttons in front.
final class HunkHeaderView: NSView {
    static let id = NSUserInterfaceItemIdentifier("hunk")
    private let stack = NSStackView()
    private let title = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.id
        title.font = .systemFont(ofSize: 11, weight: .medium)
        title.textColor = .secondaryLabelColor
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) // the buttons keep their size
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Kept while the number of lines changes under a drag.
    private var copyView: NSHostingView<CopyLines>?
    /// The width that the buttons take with the copy button's title.
    private var wide: CGFloat = 0

    /// In a narrow pane the copy button is only its icon, before the titles of the others are cut.
    private func fit() {
        guard let copyView, bounds.width > 0 else { return }
        let iconOnly = wide > bounds.width
        if copyView.rootView.iconOnly != iconOnly { copyView.rootView.iconOnly = iconOnly }
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        fit()
    }

    func configure(title text: String, buttons: [(String, () -> Void)], copy: CopyLines? = nil) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (label, run) in buttons {
            let button = ClosureButton(title: label, run: run)
            stack.addArrangedSubview(button)
        }
        if let copy {
            if let copyView { copyView.rootView = copy } else { copyView = NSHostingView(rootView: copy) }
            stack.addArrangedSubview(copyView!)
        } else {
            copyView = nil
        }
        if copyView != nil {
            wide = stack.arrangedSubviews.reduce(stack.edgeInsets.left + stack.edgeInsets.right) { $0 + $1.fittingSize.width + stack.spacing }
            fit()
        }
        title.stringValue = text
        stack.addArrangedSubview(title)
    }
}

/// Copies the selected lines, above the first of them.
struct CopyLines: View {
    let lines: Int
    /// What is selected: with something else of the same length nothing is copied yet.
    let rows: IndexSet
    let side: DiffTable.Coordinator.Side?
    /// Where the title doesn't fit beside the other buttons.
    var iconOnly = false
    let text: () -> String
    @State private var copied = false

    var body: some View {
        CopyButton(title: "Copy \(lines) Lines", copied: "Lines copied: \(lines)", iconOnly: iconOnly, small: true, done: $copied, text: text)
            .help("Copy the selected lines (⌘C)")
            .onChange(of: rows) { copied = false }
            .onChange(of: side) { copied = false }
    }
}

final class ClosureButton: NSButton {
    private var run: () -> Void = {}

    convenience init(title: String, run: @escaping () -> Void) {
        self.init(frame: .zero)
        self.title = title
        self.run = run
        bezelStyle = .push
        controlSize = .small
        font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        target = self
        action = #selector(fire)
    }

    @objc private func fire() { run() }
}

/// A table that reports when it takes keyboard focus, so the layout can follow what is being read,
/// and copies its selected rows when it is told what they say.
final class FocusTable: NSTableView {
    var onFocus: (() -> Void)?
    /// ↑ and ↓ without modifiers, when set.
    var onStep: ((Int) -> Void)?
    /// Esc, when something else than the selection is to end.
    var onEscape: (() -> Void)?

    /// The text in the lines, selected with the mouse or walked through with a cursor.
    weak var text: DiffTable.Coordinator?
    /// While there is a cursor: a click outside the diff ends it, also one that takes no focus.
    private var outside: Any?

    private func watchCursor() {
        if text?.cursor == true, outside == nil {
            outside = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let inside = event.window === self.window && self.enclosingScrollView.map { $0.bounds.contains($0.convert(event.locationInWindow, from: nil)) } == true
                    if !inside { self.text?.endCursor() }
                    self.watchCursor()
                }
                return event
            }
        } else if text?.cursor != true, let monitor = outside {
            NSEvent.removeMonitor(monitor)
            outside = nil
        }
    }

    override func viewWillMove(toWindow window: NSWindow?) {
        super.viewWillMove(toWindow: window)
        if window == nil { text?.endCursor(); watchCursor() }
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { text?.endCursor(); watchCursor() }
        return ok
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        for rect in text?.codeRects() ?? [] { addCursorRect(rect.intersection(visibleRect), cursor: .iBeam) }
    }

    /// Selects text until the button is up, scrolling at the edges.
    private func trackText(from event: NSEvent) -> Bool {
        guard let text, let window else { return false }
        var last = event, moved = false, heard = Date()
        NSEvent.stopPeriodicEvents() // starting them twice raises, and would leave the drag stuck
        NSEvent.startPeriodicEvents(afterDelay: 0.1, withPeriod: 0.05)
        defer { NSEvent.stopPeriodicEvents() }
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .periodic]) {
            if next.type == .leftMouseUp { break }
            // The button is up, but its event went elsewhere: don't wait for it forever.
            if next.type == .periodic, NSEvent.pressedMouseButtons & 1 == 0, heard.timeIntervalSinceNow < -1 { break }
            if next.type == .leftMouseDragged {
                heard = Date()
                let (a, b) = (event.locationInWindow, next.locationInWindow)
                last = next
                moved = moved || hypot(a.x - b.x, a.y - b.y) > 3 // a hand that shakes only clicks
            }
            guard moved else { continue }
            autoscroll(with: last)
            text.dragText(to: convert(last.locationInWindow, from: nil))
            text.showCaret()
        }
        return moved
    }

    private var clicks = 0

    override func keyDown(with event: NSEvent) {
        if text?.moveCursor(event.specialKey, event.modifierFlags) == true { return }
        if event.keyCode == 53, text?.cursor == true { text?.endCursor(); watchCursor(); return } // Esc: back to the changes
        let plain = event.modifierFlags.isDisjoint(with: [.shift, .command, .option, .control])
        switch event.specialKey {
        case .downArrow? where plain && onStep != nil: onStep?(1)
        case .upArrow? where plain && onStep != nil: onStep?(-1)
        case nil where plain && event.keyCode == 53 && onEscape != nil: onEscape?()
        case nil where plain && event.keyCode == 53 && !selectedRowIndexes.isEmpty: deselectAll(nil) // Esc
        default: super.keyDown(with: event)
        }
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok, !dragging { onFocus?() }
        return ok
    }

    private var dragging = false

    /// Overridden, a table takes focus on a press also on macOS 27, where it otherwise doesn't and ⌘C goes elsewhere.
    /// `super` returns when the button is up. Only then may the layout follow, or the lines move under the pointer mid-drag.
    override func mouseDown(with event: NSEvent) {
        let spot = convert(event.locationInWindow, from: nil)
        onPress?(row(at: spot), spot.x, !event.modifierFlags.isDisjoint(with: [.shift, .command]))
        plus.isHidden = true // it doesn't follow the pointer during a drag
        dragging = true
        defer { watchCursor() }
        clicks += 1
        if event.modifierFlags.isDisjoint(with: .command), text?.pressText(at: spot, clicks: event.clickCount, extending: event.modifierFlags.contains(.shift)) == true {
            window?.makeFirstResponder(self)
            let moved = trackText(from: event), click = clicks
            dragging = false
            // The layout waits for a second click, or that one would meet another word.
            DispatchQueue.main.asyncAfter(deadline: .now() + (moved ? 0 : NSEvent.doubleClickInterval)) { [weak self] in
                guard let self, clicks == click, window?.firstResponder === self else { return }
                onFocus?()
            }
            return
        }
        text?.clearText()
        super.mouseDown(with: event)
        dragging = false
        if window?.firstResponder === self { onFocus?() }
    }

    /// Told where the mouse goes down (row, x, whether it adds to the selection), before the selection changes.
    var onPress: ((Int, CGFloat, Bool) -> Void)?

    /// What the rows say, for copying: the selected side's lines, or those at an x. Nil when there is nothing to copy.
    var copyText: ((IndexSet, CGFloat?) -> String?)?

    @objc func copy(_ sender: Any?) {
        guard let copied = (sender as? NSMenuItem)?.representedObject as? String ?? text?.markedText ?? copyText?(selectedRowIndexes, nil) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(copied, forType: .string)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        guard item.action == #selector(copy(_:)) else { return super.validateUserInterfaceItem(item) }
        return (item as? NSMenuItem)?.representedObject is String || copyText?(selectedRowIndexes, nil) != nil
    }

    /// Where a comment on the line at a row and x goes; nil when lines take none.
    var commentPlace: ((Int, CGFloat) -> (x: CGFloat, run: () -> Void)?)? {
        didSet { if commentPlace == nil { plus.isHidden = true } }
    }
    private var comment: (() -> Void)?

    /// Beside the line under the pointer.
    private lazy var plus: NSButton = {
        let label = String(localized: "Comment on This Line…")
        let button = LineButton()
        button.image = NSImage(systemSymbolName: "plus.bubble.fill", accessibilityDescription: label)
        button.imagePosition = .imageOnly
        button.target = self
        button.action = #selector(writeComment)
        button.isBordered = false
        button.contentTintColor = .ottoAccent
        button.toolTip = label
        button.isHidden = true
        return button
    }()

    @objc private func writeComment() { comment?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self && $0.userInfo?["comment"] != nil }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: ["comment": true]))
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        point(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        plus.isHidden = true
    }

    override func reloadData() {
        super.reloadData()
        plus.isHidden = true // its line may be another one now
        window?.invalidateCursorRects(for: self)
    }

    /// Puts the button beside the line there. Returns whether that line takes a comment.
    @discardableResult func point(at spot: NSPoint) -> Bool {
        let row = row(at: spot)
        guard let commentPlace, row >= 0, let place = commentPlace(row, spot.x) else { plus.isHidden = true; return false }
        comment = place.run
        let line = rect(ofRow: row)
        plus.frame = NSRect(x: place.x + 1, y: line.minY, width: 20, height: min(20, line.height))
        addSubview(plus, positioned: .above, relativeTo: nil) // over rows that came since
        plus.isHidden = false
        return true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let spot = convert(event.locationInWindow, from: nil)
        let menu = NSMenu()
        // The selection when the click is in it, else the line under the pointer.
        let row = row(at: spot)
        if row >= 0, let text = selectedRowIndexes.contains(row) ? self.text?.markedText ?? copyText?(selectedRowIndexes, nil) : copyText?(IndexSet(integer: row), spot.x) {
            let item = menu.addItem(withTitle: String(localized: "Copy"), action: #selector(copy(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = text
        }
        if point(at: spot) {
            menu.addItem(withTitle: String(localized: "Comment on This Line…"), action: #selector(writeComment), keyEquivalent: "").target = self
        }
        return menu.items.isEmpty ? super.menu(for: event) : menu
    }
}

/// A button over a table's lines. It is where one starts to drag over them, just before the code: a drag, and a click
/// with ⇧ or ⌘, selects lines as if it weren't there. Only a plain click presses it.
final class LineButton: NSButton {
    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let window, let table = superview as? NSTableView else { return super.mouseDown(with: event) }
        guard event.modifierFlags.isDisjoint(with: [.shift, .command]) else { return table.mouseDown(with: event) } // adds to the selection
        highlight(true)
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let (from, to) = (event.locationInWindow, next.locationInWindow)
            if next.type == .leftMouseUp {
                highlight(false)
                if bounds.contains(convert(to, from: nil)) { sendAction(action, to: target) }
                return
            }
            guard hypot(to.x - from.x, to.y - from.y) > 3 else { continue }
            highlight(false)
            window.postEvent(next, atStart: true)
            table.mouseDown(with: event)
            return
        }
    }
}

/// Sends horizontal wheel and trackpad movement to the diff instead of scrolling the table.
final class DiffScrollView: NSScrollView {
    var onHorizontal: ((CGFloat) -> Void)?

    override func scrollWheel(with event: NSEvent) {
        if event.scrollingDeltaX != 0 { onHorizontal?(event.scrollingDeltaX) }
        super.scrollWheel(with: event) // vertical part; the table fits the width, so nothing moves sideways
    }
}

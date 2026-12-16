import AppKit
import GraftCore
import SwiftUI

/// A file's diff: header bar (file, counts, Unified/Split, wrap, open) above a fast line table.
/// For working-tree files each hunk can be staged, unstaged or discarded, whole or by selected lines.
struct DiffView: View {
    let diff: FileDiff
    let path: String
    /// The working-tree row being shown; nil for a commit's diff (read-only).
    let row: ChangeRow?
    var openInEditor: (() -> Void)?
    let onHunk: (Hunk, [UInt32]?, HunkAction) -> Void

    /// "auto" picks Split when the pane is wide enough for two readable columns.
    @AppStorage("diffLayout") private var layout = "auto"
    @AppStorage("diffWrap") private var wrap = false
    var onFocus: () -> Void = {}

    private var actions: [HunkAction] {
        guard let row, row.kind == .modified else { return [] }
        return row.staged ? [.unstage] : [.stage, .discard]
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if diff.binary {
                ContentUnavailableView("Binary file", systemImage: "doc.zipper")
            } else if diff.hunks.isEmpty {
                ContentUnavailableView("No textual changes", systemImage: "doc")
            } else {
                GeometryReader { geo in
                    // A new or deleted file has one side only: two columns would leave one empty.
                    let kinds = Set(diff.hunks.flatMap { $0.lines.map(\.kind) })
                    let twoSided = kinds.contains(.added) && kinds.contains(.removed)
                    let split = layout == "split" || (layout == "auto" && twoSided && geo.size.width >= 980)
                    DiffTable(diff: diff, actions: actions, split: split, wrap: wrap, onHunk: onHunk, onFocus: onFocus)
                }
            }
        }
        .background(Color(nsColor: .graftPaper))
    }

    private var header: some View {
        let url = URL(fileURLWithPath: path)
        let folder = url.deletingLastPathComponent().relativePath
        let lines = diff.hunks.flatMap(\.lines)
        let added = lines.filter { $0.kind == .added }.count, removed = lines.filter { $0.kind == .removed }.count
        return HStack(spacing: 10) {
            (Text(url.lastPathComponent).fontWeight(.semibold)
                + Text(folder == "." ? "" : "  \(folder)").foregroundStyle(.secondary))
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: 4) {
                Text("+\(added)").foregroundStyle(.green)
                Text("−\(removed)").foregroundStyle(.red)
            }
            .font(.callout.monospacedDigit())
            if diff.truncated {
                Text("truncated").font(.caption).foregroundStyle(.secondary).help("Only the first \(lines.count) lines are shown")
            }
            Spacer()
            Picker("Layout", selection: $layout) {
                Text("Auto").tag("auto")
                Text("Unified").tag("unified")
                Text("Split").tag("split")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Auto shows old and new side by side when the pane is wide enough")
            Toggle(isOn: $wrap) { Image(systemName: "arrow.turn.down.left") }
                .toggleStyle(.button)
                .help("Wrap long lines")
            if let openInEditor {
                Button("Open in Editor", systemImage: "arrow.up.forward.app", action: openInEditor)
                    .labelStyle(.iconOnly)
                    .help("Open in your editor (Settings ▸ Editor, or per repository in your profile)")
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .frame(height: 34)
    }
}

/// NSTableView with fixed-height (or computed, when wrapping) rows: smooth with 20 000 lines,
/// where a SwiftUI stack stutters. Lines are drawn directly; drag, ⇧- or ⌘-click to select lines.
struct DiffTable: NSViewRepresentable {
    let diff: FileDiff
    let actions: [HunkAction]
    let split: Bool
    let wrap: Bool
    let onHunk: (Hunk, [UInt32]?, HunkAction) -> Void
    var onFocus: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = FocusTable()
        table.headerView = nil
        table.style = .plain
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none // lines draw their own selection over the +/- tint
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.backgroundColor = .graftPaper
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let column = NSTableColumn(identifier: .init("diff"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        context.coordinator.table = table

        let scroll = DiffScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.onHorizontal = { [weak coordinator = context.coordinator] dx in coordinator?.shift(by: dx) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.onHunk = onHunk
        (c.table as? FocusTable)?.onFocus = onFocus
        guard c.diff != diff || c.split != split || c.wrap != wrap || c.actions != actions, let table = c.table else { return }
        let newFile = c.diff != diff
        (c.diff, c.split, c.wrap, c.actions) = (diff, split, wrap, actions)
        c.rebuild()
        // The table always fits the pane: sideways scrolling moves only the code (see shift(by:)),
        // so the line numbers stay put and both sides of a split move together.
        c.offset = 0
        table.tableColumns[0].minWidth = 200
        table.tableColumns[0].width = max(table.tableColumns[0].minWidth, scroll.contentSize.width)
        table.reloadData()
        if newFile { table.scrollRowToVisible(0) }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        enum Item { case header(Int), line(Int, Int), pair(Int, SplitRow), note(String) }

        var diff: FileDiff?
        var split = false
        var wrap = false
        var actions: [HunkAction] = []
        var onHunk: (Hunk, [UInt32]?, HunkAction) -> Void = { _, _, _ in }
        weak var table: NSTableView?
        private(set) var items: [Item] = []
        private(set) var metrics = DiffMetrics(digits: 3)
        /// Widest line's text in points.
        private var textWidth: CGFloat = 0
        /// How far the code is scrolled sideways.
        var offset: CGFloat = 0
        /// Selected line indices per hunk.
        private var picked: [Int: Set<UInt32>] = [:]

        func rebuild() {
            guard let diff else { return }
            items = []
            picked = [:]
            var longest = 0, biggest: UInt32 = 0
            for (h, hunk) in diff.hunks.enumerated() {
                items.append(.header(h))
                if split {
                    items += hunk.split.map { .pair(h, $0) }
                } else {
                    items += hunk.lines.indices.map { .line(h, $0) }
                }
                for l in hunk.lines {
                    longest = max(longest, DiffMetrics.columns(l))
                    biggest = max(biggest, l.oldLine ?? 0, l.newLine ?? 0)
                }
            }
            if diff.truncated { items.append(.note("Diff truncated: the file has too many changed lines to show.")) }
            metrics = DiffMetrics(digits: max(3, String(biggest).count))
            textWidth = CGFloat(longest) * metrics.charWidth + 24
        }

        func numberOfRows(in tableView: NSTableView) -> Int { items.count }

        /// Horizontal scroll (trackpad, or ⇧ + wheel): moves the code in every visible line.
        func shift(by dx: CGFloat) {
            guard !wrap, let table else { return }
            let width = table.bounds.width
            let visible = split ? width / 2 - metrics.sideGutter - 6 : width - metrics.unifiedGutter - 6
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
            case .header: return 30
            case .note: return 28
            case let .line(h, i):
                guard wrap else { return metrics.lineHeight }
                let width = (tableView.tableColumns.first?.width ?? 600) - metrics.unifiedGutter - 12
                return metrics.height(diff.hunks[h].lines[i], width: width)
            case let .pair(h, r):
                guard wrap else { return metrics.lineHeight }
                let width = (tableView.tableColumns.first?.width ?? 600) / 2 - metrics.sideGutter - 12
                let lines = diff.hunks[h].lines
                return max(r.left.map { metrics.height(lines[Int($0)], width: width) } ?? 0,
                           r.right.map { metrics.height(lines[Int($0)], width: width) } ?? 0)
            }
        }

        func tableViewColumnDidResize(_ notification: Notification) {
            guard wrap, let table else { return }
            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0
            table.noteHeightOfRows(withIndexesChanged: IndexSet(0..<items.count))
            NSAnimationContext.endGrouping()
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            guard !actions.isEmpty, let diff else { return false }
            switch items[row] {
            case let .line(h, i): return diff.hunks[h].lines[i].kind != .context
            case let .pair(h, r): return [r.left, r.right].contains { $0.map { diff.hunks[h].lines[Int($0)].kind != .context } ?? false }
            default: return false
            }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard let table, let diff else { return }
            picked = [:]
            for row in table.selectedRowIndexes {
                switch items[row] {
                case let .line(h, i): picked[h, default: []].insert(UInt32(i))
                case let .pair(h, r):
                    for i in [r.left, r.right].compactMap({ $0 }) where diff.hunks[h].lines[Int(i)].kind != .context {
                        picked[h, default: []].insert(i)
                    }
                default: break
                }
            }
            // Repaint what is on screen: selection tint on lines, "Stage N Lines" on hunk headers.
            let visible = table.rows(in: table.visibleRect)
            for row in visible.location..<(visible.location + visible.length) {
                switch table.view(atColumn: 0, row: row, makeIfNecessary: false) {
                case let view as DiffLineView: view.selected = table.isRowSelected(row)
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
            case let .line(h, i):
                return line(tableView, row) { $0.content = .unified(diff.hunks[h].lines[i]) }
            case let .pair(h, r):
                let lines = diff.hunks[h].lines
                return line(tableView, row) { $0.content = .split(r.left.map { lines[Int($0)] }, r.right.map { lines[Int($0)] }) }
            }
        }

        private func line(_ tableView: NSTableView, _ row: Int, _ fill: (DiffLineView) -> Void) -> DiffLineView {
            let view = tableView.makeView(withIdentifier: DiffLineView.id, owner: nil) as? DiffLineView ?? DiffLineView()
            view.metrics = metrics
            view.wrap = wrap
            view.offset = wrap ? 0 : offset
            fill(view)
            view.selected = tableView.isRowSelected(row)
            view.needsDisplay = true
            return view
        }

        private func configure(_ view: HunkHeaderView, _ h: Int) {
            guard let diff else { return }
            let hunk = diff.hunks[h]
            let lines = picked[h].map { Array($0).sorted() }
            let noun = lines.map { $0.count == 1 ? "1 Line" : "\($0.count) Lines" } ?? "Hunk"
            view.configure(title: hunk.header, buttons: actions.map { action in
                let verb = switch action { case .stage: "Stage"; case .unstage: "Unstage"; case .discard: "Discard" }
                return ("\(verb) \(noun)", { [weak self] in self?.onHunk(hunk, lines, action) })
            })
        }
    }
}

/// Font and sizes shared by every row; monospaced, so widths and wrapped heights are arithmetic.
struct DiffMetrics {
    let font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    let charWidth: CGFloat
    let lineHeight: CGFloat = 20
    /// Space above the glyphs that centres one text line in `lineHeight`.
    let inset: CGFloat
    let numberWidth: CGFloat
    /// Unified: old number, new number, +/- marker.
    var unifiedGutter: CGFloat { 2 * numberWidth + 2 * charWidth + 8 }
    /// Split: one number and the marker per side.
    var sideGutter: CGFloat { numberWidth + 2 * charWidth + 8 }

    init(digits: Int) {
        charWidth = ("M" as NSString).size(withAttributes: [.font: font]).width
        inset = ((lineHeight - NSLayoutManager().defaultLineHeight(for: font)) / 2).rounded()
        numberWidth = CGFloat(digits) * charWidth + 12
    }

    /// Display columns: a tab counts as 4.
    static func columns(_ l: DiffLine) -> Int {
        l.text.count + 3 * l.text.reduce(0) { $0 + ($1 == "\t" ? 1 : 0) } + (l.noEol ? 4 : 0)
    }

    func height(_ l: DiffLine, width: CGFloat) -> CGFloat {
        let perLine = max(1, Int(width / charWidth))
        return CGFloat(max(1, (Self.columns(l) + perLine - 1) / perLine)) * lineHeight
    }
}

/// One unified line or one side-by-side pair, drawn with Core Text: no subviews, so scrolling stays cheap.
final class DiffLineView: NSView {
    static let id = NSUserInterfaceItemIdentifier("line")
    enum Content { case unified(DiffLine), split(DiffLine?, DiffLine?) }

    var content: Content = .split(nil, nil)
    var metrics = DiffMetrics(digits: 3)
    var wrap = false
    var selected = false { didSet { if selected != oldValue { needsDisplay = true } } }
    var offset: CGFloat = 0 { didSet { if offset != oldValue { needsDisplay = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.id
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        switch content {
        case let .unified(line):
            draw(line, in: bounds, numbers: [line.oldLine, line.newLine])
        case let .split(left, right):
            let half = (bounds.width / 2).rounded()
            let l = NSRect(x: 0, y: 0, width: half, height: bounds.height)
            let r = NSRect(x: half, y: 0, width: bounds.width - half, height: bounds.height)
            for (line, rect, number) in [(left, l, left?.oldLine), (right, r, right?.newLine)] {
                if let line {
                    draw(line, in: rect, numbers: [number])
                } else {
                    NSColor.quaternaryLabelColor.withAlphaComponent(0.08).setFill()
                    rect.fill()
                }
            }
            NSColor.separatorColor.setFill()
            NSRect(x: half, y: 0, width: 1, height: bounds.height).fill()
        }
    }

    private func draw(_ line: DiffLine, in rect: NSRect, numbers: [UInt32?]) {
        let tint: NSColor? = switch line.kind {
        case .added: .systemGreen
        case .removed: .systemRed
        case .context: nil
        }
        if selected, line.kind != .context {
            NSColor.graftAccent.withAlphaComponent(0.3).setFill()
            rect.fill()
        } else if let tint {
            tint.withAlphaComponent(0.14).setFill()
            rect.fill()
        }

        let m = metrics
        var x = rect.minX
        NSColor.labelColor.withAlphaComponent(0.035).setFill() // gutter
        NSRect(x: rect.minX, y: rect.minY, width: CGFloat(numbers.count) * m.numberWidth, height: rect.height).fill()
        let numberAttrs: [NSAttributedString.Key: Any] = [.font: m.font, .foregroundColor: NSColor.tertiaryLabelColor]
        for n in numbers {
            if let n {
                let s = String(n) as NSString
                let w = s.size(withAttributes: numberAttrs).width
                s.draw(at: NSPoint(x: x + m.numberWidth - 6 - w, y: rect.minY + m.inset), withAttributes: numberAttrs)
            }
            x += m.numberWidth
        }
        let marker = switch line.kind { case .added: "+"; case .removed: "−"; case .context: " " }
        (marker as NSString).draw(at: NSPoint(x: x + 2, y: rect.minY + m.inset),
                                  withAttributes: [.font: m.font, .foregroundColor: tint ?? NSColor.tertiaryLabelColor])
        NSColor.separatorColor.setFill()
        NSRect(x: x - 1, y: rect.minY, width: 1, height: rect.height).fill()
        x += 2 * m.charWidth + 8

        let text = NSMutableAttributedString(string: line.text, attributes: [
            .font: m.font,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ])
        if let tint {
            for span in line.spans {
                if let range = Self.range(of: span, in: line.text) {
                    text.addAttribute(.backgroundColor, value: tint.withAlphaComponent(0.38), range: range)
                }
            }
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
        NSGraphicsContext.restoreGraphicsState()
    }

    private var paragraph: NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = wrap ? .byCharWrapping : .byClipping
        p.tabStops = []
        p.defaultTabInterval = 4 * metrics.charWidth
        p.lineSpacing = 2 * metrics.inset // wrapped lines keep the row rhythm
        return p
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
        title.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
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

    override func draw(_ dirtyRect: NSRect) {
        NSColor.quaternaryLabelColor.withAlphaComponent(0.12).setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }

    func configure(title text: String, buttons: [(String, () -> Void)]) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (label, run) in buttons {
            let button = ClosureButton(title: label, run: run)
            stack.addArrangedSubview(button)
        }
        title.stringValue = text
        stack.addArrangedSubview(title)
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

/// A table that reports when it takes keyboard focus, so the layout can follow what is being read.
final class FocusTable: NSTableView {
    var onFocus: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocus?() }
        return ok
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

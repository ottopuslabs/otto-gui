import AppKit
import OttoCore

/// Selecting any part of a diff's text with the mouse, and a cursor to walk through it. The diff itself can't be edited.
/// A double click brings the cursor; until then, and after Esc or a click elsewhere, ↑ and ↓ go from change to change.
struct TextPlace: Comparable {
    var key: DiffTable.Coordinator.LineKey
    /// In UTF-16 units.
    var column: Int

    static func < (a: Self, b: Self) -> Bool { a.key == b.key ? a.column < b.column : a.key < b.key }
}

struct MarkedText {
    var anchor: TextPlace, caret: TextPlace
    var start: TextPlace { min(anchor, caret) }
    var end: TextPlace { max(anchor, caret) }
    var isEmpty: Bool { anchor == caret }
}

/// Where the characters of a line are, laid out as the line is drawn.
@MainActor struct TextLayout {
    private let storage: NSTextStorage, manager = NSLayoutManager(), container: NSTextContainer
    private let lineHeight: CGFloat

    init(_ text: String, metrics: DiffMetrics, width: CGFloat, wrap: Bool) {
        storage = NSTextStorage(string: text, attributes: [.font: metrics.font, .paragraphStyle: metrics.paragraph(wrap: wrap)])
        container = NSTextContainer(size: NSSize(width: wrap ? max(10, width) : 100_000, height: 1_000_000))
        container.lineFragmentPadding = 0
        lineHeight = metrics.lineHeight
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
    }

    func column(at point: CGPoint) -> Int {
        guard storage.length > 0 else { return 0 }
        var fraction: CGFloat = 0
        let i = manager.characterIndex(for: point, in: container, fractionOfDistanceBetweenInsertionPoints: &fraction)
        let character = (storage.string as NSString).rangeOfComposedCharacterSequence(at: min(i, storage.length - 1))
        return fraction > 0.5 ? NSMaxRange(character) : character.location
    }

    /// The place before a character, as high as a line.
    func caret(_ column: Int) -> CGRect {
        guard storage.length > 0 else { return CGRect(x: 0, y: 0, width: 0, height: lineHeight) }
        let glyph = manager.glyphIndexForCharacter(at: min(column, storage.length - 1))
        let box = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        return CGRect(x: column < storage.length ? box.minX : box.maxX, y: box.minY, width: 0, height: lineHeight)
    }
}

extension DiffTable.Coordinator {
    private func code(_ key: LineKey) -> String { diff?.hunks[key.hunk].lines[Int(key.line)].text ?? "" }

    private func row(of key: LineKey) -> Int? { items.indices.first { line(row: $0, side: side) == key } }

    /// The next line in a direction that this side has.
    private func neighbour(_ key: LineKey, _ direction: Int) -> LineKey? {
        guard var row = self.row(of: key) else { return nil }
        repeat {
            row += direction
            if let found = line(row: row, side: side) { return found }
        } while items.indices.contains(row)
        return nil
    }

    /// Where the code starts on the selected side, and its width.
    private var codeSpan: (x: CGFloat, width: CGFloat) {
        let all = table?.bounds.width ?? 0
        guard split else { return (metrics.gutter, all - metrics.gutter - 6) }
        let half = (all / 2).rounded()
        return side == .old ? (metrics.gutter, half - metrics.gutter - 6) : (half + metrics.gutter, all - half - metrics.gutter - 6)
    }

    private func layout(_ key: LineKey) -> TextLayout { TextLayout(code(key), metrics: metrics, width: codeSpan.width, wrap: wrap) }

    /// The place at a point of the table. Over a title or a card, and where this side is empty, the end of the
    /// nearest line on the way back to `from`.
    private func place(at point: CGPoint, from: LineKey? = nil) -> TextPlace? {
        guard let table, !items.isEmpty else { return nil }
        let hit = table.row(at: CGPoint(x: 1, y: point.y))
        var row = hit >= 0 ? hit : point.y < 0 ? 0 : items.count - 1
        if hit >= 0, let key = line(row: row, side: side) {
            let spot = CGPoint(x: point.x - codeSpan.x + (wrap ? 0 : offset), y: wrap ? point.y - table.rect(ofRow: row).minY - metrics.inset : 1)
            return TextPlace(key: key, column: layout(key).column(at: spot))
        }
        guard let from, let start = self.row(of: from) else { return nil }
        let back = row < start ? 1 : -1
        while items.indices.contains(row) {
            if let key = line(row: row, side: side) { return TextPlace(key: key, column: back > 0 ? 0 : code(key).utf16.count) }
            row += back
        }
        return nil
    }

    /// A press on the code; false beside it, where whole lines are selected.
    func pressText(at point: CGPoint, clicks: Int, extending: Bool) -> Bool {
        let span = codeSpan
        guard let table, point.x >= span.x, point.x <= span.x + span.width + 6, table.row(at: point) >= 0, let place = place(at: point) else { return false }
        if extending {
            guard marked != nil else { return false }
            marked?.caret = place
        } else if clicks == 1 {
            marked = MarkedText(anchor: place, caret: place)
        } else {
            let text = code(place.key) as NSString
            let range = clicks == 2 ? Self.word(in: text, at: place.column) : NSRange(location: 0, length: text.length)
            marked = MarkedText(anchor: TextPlace(key: place.key, column: range.location), caret: TextPlace(key: place.key, column: NSMaxRange(range)))
            cursor = true
        }
        goal = nil
        followMark()
        return true
    }

    func dragText(to point: CGPoint) {
        guard let marked, let place = place(at: point, from: marked.anchor.key), place != marked.caret else { return }
        self.marked?.caret = place
        followMark()
    }

    /// Selects the rows the text is in, which are what the buttons act on, and shows it all.
    private func followMark() {
        guard let table, let marked, let first = self.row(of: marked.start.key), let last = self.row(of: marked.end.key), first <= last else { return }
        marking = true
        table.selectRowIndexes(IndexSet((first...last).filter { line(row: $0, side: side) != nil }), byExtendingSelection: false)
        marking = false
        selectionChanged()
    }

    func clearText() {
        guard marked != nil || cursor else { return }
        (marked, cursor, goal) = (nil, false, nil)
        selectionChanged()
    }

    /// What is selected stays, without the cursor.
    func endCursor() {
        guard cursor else { return }
        cursor = false
        if marked?.isEmpty == true { marked = nil }
        selectionChanged()
    }

    var markedText: String? {
        guard let marked, !marked.isEmpty, let first = self.row(of: marked.start.key), let last = self.row(of: marked.end.key), first <= last else { return nil }
        return (first...last).compactMap { row in
            guard let key = line(row: row, side: side) else { return nil }
            let text = code(key) as NSString
            return range(in: key, length: text.length).map { text.substring(with: $0) }
        }.joined(separator: "\n")
    }

    private func range(in key: LineKey, length: Int) -> NSRange? {
        guard let marked, !marked.isEmpty, key >= marked.start.key, key <= marked.end.key else { return nil }
        let from = key == marked.start.key ? marked.start.column : 0
        return NSRange(location: from, length: (key == marked.end.key ? marked.end.column : length) - from)
    }

    /// What a row shows of it.
    func mark(row: Int) -> DiffLineView.Mark? {
        guard let marked, let key = line(row: row, side: side) else { return nil }
        let caret = cursor && marked.caret.key == key ? marked.caret.column : nil
        let range = range(in: key, length: code(key).utf16.count)
        guard caret != nil || range != nil else { return nil }
        return .init(new: split && side != .old, range: range, goesOn: range != nil && key < marked.end.key, caret: caret)
    }

    /// Letters, digits and _ around a place, else the run of spaces or the one character there.
    static func word(in text: NSString, at column: Int) -> NSRange {
        guard text.length > 0 else { return NSRange(location: 0, length: 0) }
        func kind(_ i: Int) -> Int {
            let c = text.substring(with: text.rangeOfComposedCharacterSequence(at: i))
            return c == "_" || c.first?.isLetter == true || c.first?.isNumber == true ? 0 : c.first?.isWhitespace == true ? 1 : 2
        }
        var at = min(column, text.length - 1)
        if column > 0, kind(at) != 0, kind(column - 1) == 0 { at = column - 1 } // the click was on the right half of its last letter
        guard kind(at) != 2 else { return text.rangeOfComposedCharacterSequence(at: at) }
        var (from, to) = (at, at + 1)
        while from > 0, kind(from - 1) == kind(at) { from -= 1 }
        while to < text.length, kind(to) == kind(at) { to += 1 }
        return NSRange(location: from, length: to - from)
    }

    /// Moves the cursor; false when there is none or the key isn't one that moves it.
    func moveCursor(_ key: NSEvent.SpecialKey?, _ flags: NSEvent.ModifierFlags) -> Bool {
        guard cursor, let marked, let table else { return false }
        let far = flags.contains(.command), word = flags.contains(.option), extending = flags.contains(.shift)
        var to = marked.caret
        let text = code(to.key) as NSString
        var goal: CGFloat?
        switch key {
        case .leftArrow? where !marked.isEmpty && !extending && !far && !word: to = marked.start
        case .rightArrow? where !marked.isEmpty && !extending && !far && !word: to = marked.end
        case .home?: to.column = 0
        case .end?: to.column = text.length
        case .leftArrow?:
            if far { to.column = 0 }
            else if to.column == 0 { if let up = neighbour(to.key, -1) { to = TextPlace(key: up, column: code(up).utf16.count) } }
            else if word {
                while to.column > 0, text.substring(with: NSRange(location: to.column - 1, length: 1)) == " " { to.column -= 1 }
                if to.column > 0 { to.column = min(to.column - 1, Self.word(in: text, at: to.column - 1).location) }
            } else { to.column = text.rangeOfComposedCharacterSequence(at: to.column - 1).location }
        case .rightArrow?:
            if far { to.column = text.length }
            else if to.column >= text.length { if let down = neighbour(to.key, 1) { to = TextPlace(key: down, column: 0) } }
            else if word {
                while to.column < text.length, text.substring(with: NSRange(location: to.column, length: 1)) == " " { to.column += 1 }
                if to.column < text.length { to.column = max(to.column + 1, NSMaxRange(Self.word(in: text, at: to.column))) }
            } else { to.column = NSMaxRange(text.rangeOfComposedCharacterSequence(at: to.column)) }
        case .upArrow?, .downArrow?:
            let direction = key == .upArrow ? -1 : 1
            if far {
                let rows = direction < 0 ? Array(items.indices) : items.indices.reversed()
                guard let end = rows.lazy.compactMap({ self.line(row: $0, side: self.side) }).first else { return true }
                to = TextPlace(key: end, column: direction < 0 ? 0 : code(end).utf16.count)
                break
            }
            let here = layout(to.key), box = here.caret(to.column), x = self.goal ?? box.minX
            goal = x
            // Within a wrapped line first, then on to the next one.
            let y = box.midY + CGFloat(direction) * metrics.lineHeight
            if y > 0, y < here.caret(text.length).maxY { to.column = here.column(at: CGPoint(x: x, y: y)) }
            else if let next = neighbour(to.key, direction) {
                let there = layout(next)
                to = TextPlace(key: next, column: there.column(at: CGPoint(x: x, y: direction > 0 ? 1 : there.caret(code(next).utf16.count).midY)))
            } else { to.column = direction < 0 ? 0 : text.length }
        default: return false
        }
        self.goal = goal
        self.marked = MarkedText(anchor: extending ? marked.anchor : to, caret: to)
        followMark()
        if let row = self.row(of: to.key) { table.scrollRowToVisible(row) }
        showCaret()
        return true
    }

    /// Scrolls a long line sideways to the caret.
    func showCaret() {
        guard !wrap, let marked else { return }
        let x = layout(marked.caret.key).caret(marked.caret.column).minX - offset
        if x < 0 { shift(by: 40 - x) } else if x > codeSpan.width { shift(by: codeSpan.width - x - 40) }
    }

    /// Where the pointer is over text, among the rows on screen.
    func codeRects() -> [CGRect] {
        guard let table else { return [] }
        let seen = table.rows(in: table.visibleRect), half = (table.bounds.width / 2).rounded(), gutter = metrics.gutter
        return (seen.location..<NSMaxRange(seen)).flatMap { row -> [CGRect] in
            guard items.indices.contains(row) else { return [] }
            let r = table.rect(ofRow: row)
            func part(_ from: CGFloat, _ to: CGFloat) -> CGRect { CGRect(x: from + gutter, y: r.minY, width: max(0, to - from - gutter), height: r.height) }
            return switch items[row] {
            case .line: [part(0, r.maxX)]
            case let .pair(_, p): (p.left == nil ? [] : [part(0, half)]) + (p.right == nil ? [] : [part(half, r.maxX)])
            default: []
            }
        }
    }
}

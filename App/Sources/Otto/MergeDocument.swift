import AppKit
import OttoCore

/// What the merge editor marks in a file: a conflict, or a change only one side made, by its number.
enum MergeItem: Equatable { case conflict(Int), change(Int) }

/// Where the conflicts are in the result while it is edited, and which are still open.
struct MergeState: Equatable {
    var ranges: [NSRange]
    var open: [Bool]
    /// The changes only one side made, and how many conflicts come before each.
    var changes: [NSRange] = []
    var behind: [Int] = []

    var left: Int { open.filter { $0 }.count }

    /// `old` was replaced by `length` characters. An open conflict is decided once something is written
    /// into it; `blank` text (or only deleting) leaves it open.
    mutating func edited(_ old: NSRange, length: Int, blank: Bool) {
        var claimed = false // text put between two conflicts belongs to one of them
        for i in ranges.indices where Self.follow(&ranges[i], old, length, fillsEmpty: open[i], &claimed) && !blank { open[i] = false }
        for i in changes.indices { _ = Self.follow(&changes[i], old, length, fillsEmpty: false, &claimed) }
    }

    /// Moves `range` along with an edit; true when the edit was in it.
    private static func follow(_ range: inout NSRange, _ old: NSRange, _ length: Int, fillsEmpty: Bool, _ claimed: inout Bool) -> Bool {
        let delta = length - old.length
        let from = old.location, to = NSMaxRange(old)
        let start = range.location, end = NSMaxRange(range)
        if old.length == 0 {
            if !claimed, start <= from, from < end || (start == end && from == start && fillsEmpty) {
                range.length += delta
                claimed = true
                return true
            }
            if from < start || (from == start && start < end) || (from == start && claimed) { range.location += delta }
            return false
        } else if to <= start {
            range.location += delta
            return false
        } else if from >= end {
            return false
        } else if from >= start, to <= end {
            range.length += delta
        } else if from >= start { // runs on behind it
            range.length = from - start + length
        } else if to < end { // starts before it
            range = NSRange(location: from + length, length: end - to)
        } else { // all of it is gone
            range = NSRange(location: from + length, length: 0)
        }
        return true
    }

    subscript(_ item: MergeItem) -> NSRange {
        switch item {
        case let .conflict(i): ranges[i]
        case let .change(k): changes[k]
        }
    }

    /// Conflict `i` as a whole was replaced by `length` characters.
    mutating func replaced(_ i: Int, length: Int, open isOpen: Bool) {
        let delta = length - ranges[i].length
        ranges[i].length = length
        for j in ranges.indices where j > i { ranges[j].location += delta }
        for k in changes.indices where behind[k] > i { changes[k].location += delta }
        open[i] = isOpen
    }

    /// Change `k` as a whole was replaced by `length` characters.
    mutating func replaced(change k: Int, length: Int) {
        let delta = length - changes[k].length
        changes[k].length = length
        for j in changes.indices where j > k { changes[j].location += delta }
        for i in ranges.indices where i >= behind[k] { ranges[i].location += delta }
    }
}

/// Comparing without whitespace: spaces, tabs, line endings and empty lines don't count.
enum Whitespace {
    static let key = "mergeIgnoreWhitespace"

    static func only(_ a: String, _ b: String) -> Bool {
        func words(_ text: String) -> [String] { text.split(whereSeparator: \.isNewline).map { $0.filter { !$0.isWhitespace } }.filter { !$0.isEmpty } }
        return words(a) == words(b)
    }

    /// What a conflict comes to when a side that changed only whitespace gives way; nil for a real one.
    static func resolution(_ r: ConflictRegion) -> String? {
        if only(r.ours, r.theirs) { return r.ours }
        guard let base = r.base else { return nil }
        return only(r.ours, base) ? r.theirs : only(r.theirs, base) ? r.ours : nil
    }
}

/// The result of one conflicted file: ordinary text with its own undo, and the conflicts in it. Kept by
/// the model while the file is conflicted, so looking at another file loses nothing.
@MainActor @Observable final class MergeDocument: NSObject, @preconcurrency NSTextStorageDelegate {
    let path: String
    let file: ConflictFile
    /// Line ending of the file, for the lines typed and pasted into it.
    let eol: String
    /// The conflicts and the changes only one side made, in the order of the file.
    let items: [MergeItem]
    /// Changes and conflicts that are only about whitespace.
    @ObservationIgnored private(set) lazy var spaceChanges = file.changes.map { Whitespace.only($0.before, $0.after) }
    @ObservationIgnored private(set) lazy var spaceConflicts = file.regions.map(Whitespace.resolution)
    private(set) var state: MergeState
    /// Counts the edits: text can change where `state` stays the same.
    private(set) var edits = 0
    /// The conflict F7 and the arrows in the header went to, or the one the insertion point is in.
    var current = 0

    @ObservationIgnored let storage = NSTextStorage()
    @ObservationIgnored let undo = UndoManager()
    /// The view the result is edited in: changes go through it, so that ⌘Z knows them.
    @ObservationIgnored weak var view: NSTextView?
    /// The proposals that were filled in already; a conflict opened again afterwards stays open.
    @ObservationIgnored private var filled: UUID?
    @ObservationIgnored private var replacing: (item: MergeItem, open: Bool)?
    /// The state that belonged to each text so far. Undo and redo only ever lead back to one of them.
    /// ponytail: hashes the whole text per keystroke; a few ms for a file of a megabyte.
    @ObservationIgnored private var seen: [Int: MergeState] = [:]

    init(path: String, file: ConflictFile) {
        self.path = path
        self.file = file
        eol = file.source.contains("\r\n") ? "\r\n" : "\n"
        // An open conflict is one empty line, to have a place to type. git took the other changes already.
        let (text, ranges, items) = Self.join(file, Array(repeating: eol, count: file.regions.count), changes: file.changes.map(\.after))
        self.items = items
        var conflicts: [NSRange] = [], changes: [NSRange] = []
        for (item, range) in zip(items, ranges) { if case .conflict = item { conflicts.append(range) } else { changes.append(range) } }
        state = MergeState(ranges: conflicts, open: conflicts.map { _ in true }, changes: changes, behind: file.changes.map { Int($0.text) })
        super.init()
        storage.setAttributedString(NSAttributedString(string: text))
        storage.delegate = self
        seen[storage.string.hashValue] = state
    }

    var text: String { storage.string }

    /// The file with `parts` in place of its conflicts and `changes` in place of what one side changed, and where they are.
    static func join(_ file: ConflictFile, _ parts: [String], changes: [String]) -> (text: String, ranges: [NSRange], items: [MergeItem]) {
        let out = NSMutableString()
        var ranges: [NSRange] = [], items: [MergeItem] = []
        func add(_ item: MergeItem, _ text: String) {
            ranges.append(NSRange(location: out.length, length: (text as NSString).length))
            items.append(item)
            out.append(text)
        }
        var k = 0
        for (t, text) in file.texts.enumerated() {
            let text = text as NSString
            var from = 0
            while k < file.changes.count, file.changes[k].text == t {
                let at = Int(file.changes[k].at)
                out.append(text.substring(with: NSRange(location: from, length: at - from)))
                add(.change(k), changes[k])
                from = at + (file.changes[k].after as NSString).length
                k += 1
            }
            out.append(text.substring(from: from))
            if t < parts.count { add(.conflict(t), parts[t]) }
        }
        return (out as String, ranges, items)
    }

    func content(_ i: Int) -> String { (storage.string as NSString).substring(with: state.ranges[i]) }

    // MARK: What only one side changed

    enum Taken: Equatable { case yes, no, edited }

    /// Whether the result has change `k`, the lines from before it, or something typed there.
    func taken(_ k: Int) -> Taken {
        _ = edits
        let text = (storage.string as NSString).substring(with: state.changes[k]) as NSString
        // By the bytes: == takes two spellings of é for the same.
        return text.isEqual(to: file.changes[k].after) ? .yes : text.isEqual(to: file.changes[k].before) ? .no : .edited
    }

    /// Takes change `k` into the result, or puts the lines from before it there.
    func take(change k: Int, _ yes: Bool) { replace(.change(k), with: yes ? file.changes[k].after : file.changes[k].before) }

    /// The changes that are marked: all, or without those that are only whitespace.
    func marked(ignoringSpace: Bool) -> [Int] { file.changes.indices.filter { !ignoringSpace || !spaceChanges[$0] } }

    /// What taking (or ignoring) every change of `side`, or of both, would do something to. Lines edited by
    /// hand stay as they are. Without whitespace, a conflict that is only about that is none.
    func pending(_ yes: Bool, from side: Side? = nil, ignoringSpace: Bool) -> [MergeItem] {
        let changes = marked(ignoringSpace: ignoringSpace).filter { (side == nil || file.changes[$0].side == side) && taken($0) == (yes ? .no : .yes) }
        let conflicts = yes && side == nil && ignoringSpace ? state.open.indices.filter { state.open[$0] && spaceConflicts[$0] != nil } : []
        return changes.map(MergeItem.change) + conflicts.map(MergeItem.conflict)
    }

    /// Takes or ignores all of them, as one step for undo.
    func takeAll(_ yes: Bool, from side: Side? = nil, ignoringSpace: Bool) {
        let all = pending(yes, from: side, ignoringSpace: ignoringSpace)
        guard !all.isEmpty, let view else { return }
        view.window?.makeFirstResponder(view) // where ⌘Z takes it back
        undo.beginUndoGrouping()
        for item in all {
            switch item {
            case let .change(k): take(change: k, yes)
            case let .conflict(i): accept(i, spaceConflicts[i] ?? "")
            }
        }
        undo.endUndoGrouping()
    }

    // MARK: Conflicts

    /// Decides conflict `i` with `text`, as one step for undo.
    func accept(_ i: Int, _ text: String) { replace(.conflict(i), with: text) }

    /// Decides every conflict with its text, as one step for undo. What merged cleanly stays.
    func acceptAll(_ texts: [String]) {
        undo.beginUndoGrouping()
        for (i, text) in texts.enumerated() { accept(i, text) }
        undo.endUndoGrouping()
    }

    /// Counts conflict `i` as open again, with nothing in it.
    func reopen(_ i: Int) { replace(.conflict(i), with: eol, open: true) }

    private func replace(_ item: MergeItem, with text: String, open: Bool = false) {
        guard let view else { return }
        view.breakUndoCoalescing()
        let range = state[item]
        guard view.shouldChangeText(in: range, replacementString: text) else { return }
        replacing = (item, open)
        storage.replaceCharacters(in: range, with: text)
        if replacing != nil { // nothing to nothing: the text system reports no edit
            replacing = nil
            if case let .conflict(i) = item { state.open[i] = open }
            seen[storage.string.hashValue] = state
        }
        view.didChangeText()
        view.breakUndoCoalescing()
    }

    /// Whether these are the conflicts of this file. Compared by the two sides only: git names them
    /// differently in a conflict that was resolved and brought back.
    func fits(_ regions: [ConflictRegion]) -> Bool {
        file.regions.elementsEqual(regions) { $0.ours == $1.ours && $0.theirs == $1.theirs }
    }

    /// Fills each open conflict with the AI's proposal, once for each time it answered. ⌘Z takes them out again.
    func fill(_ proposals: (answers: [Proposal], id: UUID)?) {
        guard let proposals, proposals.id != filled, view != nil else { return }
        filled = proposals.id
        for (i, p) in proposals.answers.enumerated() where state.open[i] {
            if let text = p.resolution { accept(i, text) }
        }
    }

    func textStorage(_ storage: NSTextStorage, didProcessEditing mask: NSTextStorageEditActions, range: NSRange, changeInLength delta: Int) {
        guard mask.contains(.editedCharacters) else { return }
        edits += 1
        let key = storage.string.hashValue
        if undo.isUndoing || undo.isRedoing, let known = seen[key] {
            state = known
            return
        }
        if let (item, open) = replacing {
            replacing = nil
            switch item {
            case let .conflict(i): state.replaced(i, length: state.ranges[i].length + delta, open: open)
            case let .change(k): state.replaced(change: k, length: state.changes[k].length + delta)
            }
        } else {
            let blank = (storage.string as NSString).substring(with: range).allSatisfy(\.isWhitespace)
            state.edited(NSRange(location: range.location, length: range.length - delta), length: range.length, blank: blank)
        }
        seen[key] = state
    }
}

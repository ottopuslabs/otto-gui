import AppKit
import OttoCore

/// Where the conflicts are in the result while it is edited, and which are still open.
struct MergeState: Equatable {
    var ranges: [NSRange]
    var open: [Bool]

    var left: Int { open.filter { $0 }.count }

    /// `old` was replaced by `length` characters. An open conflict is decided once something is written
    /// into it; `blank` text (or only deleting) leaves it open.
    mutating func edited(_ old: NSRange, length: Int, blank: Bool) {
        let delta = length - old.length
        let from = old.location, to = NSMaxRange(old)
        var claimed = false // text put between two conflicts belongs to one of them
        for i in ranges.indices {
            let start = ranges[i].location, end = NSMaxRange(ranges[i])
            var touched = true
            if old.length == 0 {
                if !claimed, start <= from, from < end || (start == end && from == start && open[i]) {
                    ranges[i].length += delta
                    claimed = true
                } else {
                    if from < start || (from == start && start < end) || (from == start && claimed) { ranges[i].location += delta }
                    touched = false
                }
            } else if to <= start {
                ranges[i].location += delta
                touched = false
            } else if from >= end {
                touched = false
            } else if from >= start, to <= end {
                ranges[i].length += delta
            } else if from >= start { // runs on behind the conflict
                ranges[i].length = from - start + length
            } else if to < end { // starts before it
                ranges[i] = NSRange(location: from + length, length: end - to)
            } else { // all of it is gone
                ranges[i] = NSRange(location: from + length, length: 0)
            }
            if touched, !blank { open[i] = false }
        }
    }

    /// Conflict `i` as a whole was replaced by `length` characters.
    mutating func replaced(_ i: Int, length: Int, open isOpen: Bool) {
        let delta = length - ranges[i].length
        ranges[i].length = length
        for j in ranges.indices where j > i { ranges[j].location += delta }
        open[i] = isOpen
    }
}

/// The result of one conflicted file: ordinary text with its own undo, and the conflicts in it. Kept by
/// the model while the file is conflicted, so looking at another file loses nothing.
@MainActor @Observable final class MergeDocument: NSObject, @preconcurrency NSTextStorageDelegate {
    let path: String
    let file: ConflictFile
    /// Line ending of the file, for the lines typed and pasted into it.
    let eol: String
    private(set) var state: MergeState
    /// The conflict F7 and the arrows in the header went to, or the one the insertion point is in.
    var current = 0

    @ObservationIgnored let storage = NSTextStorage()
    @ObservationIgnored let undo = UndoManager()
    /// The view the result is edited in: changes go through it, so that ⌘Z knows them.
    @ObservationIgnored weak var view: NSTextView?
    /// The proposals that were filled in already; a conflict opened again afterwards stays open.
    @ObservationIgnored private var filled: UUID?
    @ObservationIgnored private var replacing: (index: Int, open: Bool)?
    /// The state that belonged to each text so far. Undo and redo only ever lead back to one of them.
    /// ponytail: hashes the whole text per keystroke; a few ms for a file of a megabyte.
    @ObservationIgnored private var seen: [Int: MergeState] = [:]

    init(path: String, file: ConflictFile) {
        self.path = path
        self.file = file
        eol = file.source.contains("\r\n") ? "\r\n" : "\n"
        // An open conflict is one empty line, to have a place to type.
        let (text, ranges) = Self.join(file, Array(repeating: eol, count: file.regions.count))
        state = MergeState(ranges: ranges, open: ranges.map { _ in true })
        super.init()
        storage.setAttributedString(NSAttributedString(string: text))
        storage.delegate = self
        seen[storage.string.hashValue] = state
    }

    var text: String { storage.string }

    /// The file with `parts` in place of its conflicts, and where they are.
    static func join(_ file: ConflictFile, _ parts: [String]) -> (text: String, ranges: [NSRange]) {
        var text = file.texts[0], at = (text as NSString).length
        var ranges: [NSRange] = []
        for (i, part) in parts.enumerated() {
            let length = (part as NSString).length
            ranges.append(NSRange(location: at, length: length))
            text += part + file.texts[i + 1]
            at += length + (file.texts[i + 1] as NSString).length
        }
        return (text, ranges)
    }

    func content(_ i: Int) -> String { (storage.string as NSString).substring(with: state.ranges[i]) }

    /// Decides conflict `i` with `text`, as one step for undo.
    func accept(_ i: Int, _ text: String) { replace(i, with: text, open: false) }

    /// Decides every conflict with its text, as one step for undo. What merged cleanly stays.
    func acceptAll(_ texts: [String]) {
        undo.beginUndoGrouping()
        for (i, text) in texts.enumerated() { accept(i, text) }
        undo.endUndoGrouping()
    }

    /// Counts conflict `i` as open again, with nothing in it.
    func reopen(_ i: Int) { replace(i, with: eol, open: true) }

    private func replace(_ i: Int, with text: String, open: Bool) {
        guard let view else { return }
        view.breakUndoCoalescing()
        let range = state.ranges[i]
        guard view.shouldChangeText(in: range, replacementString: text) else { return }
        replacing = (i, open)
        storage.replaceCharacters(in: range, with: text)
        if replacing != nil { // nothing to nothing: the text system reports no edit
            replacing = nil
            state.open[i] = open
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
        let key = storage.string.hashValue
        if undo.isUndoing || undo.isRedoing, let known = seen[key] {
            state = known
            return
        }
        if let (i, open) = replacing {
            replacing = nil
            state.replaced(i, length: state.ranges[i].length + delta, open: open)
        } else {
            let blank = (storage.string as NSString).substring(with: range).allSatisfy(\.isWhitespace)
            state.edited(NSRange(location: range.location, length: range.length - delta), length: range.length, blank: blank)
        }
        seen[key] = state
    }
}

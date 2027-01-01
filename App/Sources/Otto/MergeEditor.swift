import AppKit
import OttoCore
import SwiftUI

/// The code panes of a merge: ours and theirs (with the base between them on request) above the
/// result, which is an ordinary text editor over the whole file. They scroll together.
struct MergeEditor: NSViewRepresentable {
    let document: MergeDocument
    let labels: (ours: String, theirs: String)
    let proposals: (answers: [Proposal], id: UUID)?
    let showBase: Bool
    var ignoreSpace = false

    func makeCoordinator() -> Coordinator { Coordinator(document) }

    func makeNSView(context: Context) -> NSSplitView { context.coordinator.outer }

    func updateNSView(_ view: NSSplitView, context: Context) {
        // Read here so that SwiftUI comes back when they change.
        _ = (document.state, document.edits, document.current)
        context.coordinator.update(labels: labels, proposals: proposals, showBase: showBase, ignoreSpace: ignoreSpace)
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate, NSSplitViewDelegate {
        let document: MergeDocument
        let outer = PaneSplit(), top = PaneSplit()
        let ours: CodePane, base: CodePane?, theirs: CodePane, result: CodePane
        private var proposals: [Proposal]?
        private var ignoreSpace = false
        /// The place of each conflict among the document's items.
        private let places: [Int]
        private var syncing = false
        private var shown: Int?
        /// How tall the result was when it was scrolled to the conflict it opened at, until the user does something.
        private var landed: CGFloat?
        private var observers: [NSObjectProtocol] = []

        private var sides: [CodePane] { [ours, base, theirs].compactMap { $0 }.filter { $0.superview != nil } }
        private var panes: [CodePane] { sides + [result] }

        init(_ document: MergeDocument) {
            self.document = document
            let syntax = Syntax(path: document.path)
            let regions = document.file.regions
            let changes = document.file.changes
            /// A side as it is: with its own changes, and the lines from before in place of the other's.
            func side(_ parts: [String], _ side: Side?, _ color: NSColor) -> CodePane {
                let (text, ranges, items) = MergeDocument.join(document.file, parts, changes: changes.map { $0.side == side ? $0.after : $0.before })
                return CodePane(storage: NSTextStorage(string: text), ranges: ranges, items: items, syntax: syntax, color: color)
            }
            places = document.items.indices.filter { if case .conflict = document.items[$0] { true } else { false } }
            ours = side(regions.map(\.ours), .ours, Self.color(.ours))
            theirs = side(regions.map(\.theirs), .theirs, Self.color(.theirs))
            base = regions.contains { $0.base != nil } ? side(regions.map { $0.base ?? "" }, nil, .secondaryLabelColor) : nil
            result = CodePane(storage: document.storage, ranges: document.items.map { document.state[$0] }, items: document.items, syntax: syntax, color: NSColor.Fill.orange, eol: document.eol)
            super.init()
            document.view = result.code
            ours.all = .init(label: "Accept All Left", help: "Take the current lines for every conflict in this file (⌥⌘←)", key: .leftArrow) { [weak self] in self?.decideAll(regions.map(\.ours)) }
            theirs.all = .init(label: "Accept All Right", help: "Take the incoming lines for every conflict in this file (⌥⌘→)", key: .rightArrow) { [weak self] in self?.decideAll(regions.map(\.theirs)) }
            result.code.delegate = self
            result.marks.go = { [weak self] in
                if let self, case let .conflict(i) = self.document.items[$0] { self.document.current = i }
            }
            for pane in [ours, theirs] { pane.take = { [weak self, weak pane] in if let self, let pane { self.take($0, $1, in: pane) } } }

            outer.isVertical = false
            top.isVertical = true
            top.addArrangedSubview(ours)
            top.addArrangedSubview(theirs)
            if !regions.isEmpty { outer.addArrangedSubview(top) } // one side deleted the file: there is only the result
            outer.addArrangedSubview(result)
            for split in [outer, top] {
                split.dividerStyle = .thin
                split.delegate = self
            }
            for pane in [ours, base, theirs, result].compactMap({ $0 }) {
                pane.scroll.contentView.postsBoundsChangedNotifications = true
                observers.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: pane.scroll.contentView, queue: nil) { [weak self, weak pane] _ in
                    MainActor.assumeIsolated { if let self, let pane { self.scrolled(pane) } }
                })
                pane.keyPressed = { [weak self] in self?.landed = nil } // Page Down scrolls without either of these
                for name in [NSScrollView.willStartLiveScrollNotification, NSScrollView.didLiveScrollNotification] {
                    observers.append(NotificationCenter.default.addObserver(forName: name, object: pane.scroll, queue: nil) { [weak self] _ in
                        MainActor.assumeIsolated { self?.landed = nil }
                    })
                }
            }
            result.scroll.contentView.postsFrameChangedNotifications = true
            observers.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: result.scroll.contentView, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.resized() }
            })
        }

        private static func color(_ side: Side) -> NSColor { side == .ours ? NSColor.Fill.blue : NSColor.Fill.purple }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }

        func update(labels: (ours: String, theirs: String), proposals: (answers: [Proposal], id: UUID)?, showBase: Bool, ignoreSpace: Bool = false) {
            self.proposals = proposals?.answers
            self.ignoreSpace = ignoreSpace
            let toggled = base.map { showBase != ($0.superview != nil) } ?? false
            if let base, toggled {
                if showBase { top.insertArrangedSubview(base, at: 1) } else { base.removeFromSuperview() }
                top.even()
            }
            ours.title = .init(role: String(localized: "Current"), name: labels.ours)
            theirs.title = .init(role: String(localized: "Incoming"), name: labels.theirs)
            base?.title = .init(role: String(localized: "Base"), name: "")
            result.title = .init(role: String(localized: "Result"), name: "")
            document.fill(proposals)
            refresh()
            if toggled { // the base comes in at its top, which must not take the others there
                syncing = true
                outer.layoutSubtreeIfNeeded()
                syncing = false
                scrolled(result)
            }
            if shown != document.current {
                let first = shown == nil
                shown = document.current
                if first { // not laid out yet
                    DispatchQueue.main.async { [weak self] in self?.land() }
                } else if !holdsCaret(document.current) {
                    landed = nil
                    show(document.current, animated: true)
                }
            }
        }

        /// Brings the bands, the actions and the line numbers up to date with the document.
        private func refresh() {
            let state = document.state, regions = document.file.regions, items = document.items
            let current = places.indices.contains(document.current) ? places[document.current] : -1
            // The sides keep level with each other: a shorter one is padded.
            let heights = items.indices.map { i in sides.map { $0.lines(in: i) }.max() ?? 0 }
            let marked = Set(document.marked(ignoringSpace: ignoreSpace))
            func looks(_ side: Side?) -> [CodePane.Look?] {
                items.map {
                    guard case let .change(k) = $0 else { return nil }
                    let from = document.file.changes[k].side
                    return .init(color: Self.color(from), taken: document.taken(k), shown: marked.contains(k), own: from == side)
                }
            }
            for (pane, side) in [(ours, Side.ours), (base, nil), (theirs, .theirs)] as [(CodePane?, Side?)] {
                guard let pane, pane.superview != nil else { continue }
                pane.arrange(ranges: pane.ranges, heights: heights, current: current, looks: looks(side))
            }
            let open = items.map { if case let .conflict(i) = $0 { state.open[i] } else { false } }
            result.arrange(ranges: items.map { state[$0] }, heights: nil, current: current, open: open, looks: looks(nil))
            for (i, r) in regions.enumerated() {
                let content = document.content(i)
                func isTaken(_ text: String) -> Bool { !state.open[i] && content == text }
                ours.setActions(places[i], SideActions(primary: "Accept Current", taken: isTaken(r.ours), bothHelp: "Both, current first", take: { [weak self] in self?.decide(i, r.ours) },
                                               both: { [weak self] in self?.decide(i, r.ours + r.theirs) }))
                theirs.setActions(places[i], SideActions(primary: "Accept Incoming", taken: isTaken(r.theirs), bothHelp: "Both, incoming first", take: { [weak self] in self?.decide(i, r.theirs) },
                                                 both: { [weak self] in self?.decide(i, r.theirs + r.ours) }))
                let proposal = proposals.flatMap { $0.indices.contains(i) ? $0[i] : nil }
                result.setActions(places[i], ResultActions(number: i + 1, count: regions.count, open: state.open[i], spaceOnly: ignoreSpace && document.spaceConflicts[i] != nil, proposal: proposal,
                                                   proposalTaken: proposal?.resolution.map(isTaken) ?? false,
                                                   ours: { [weak self] in self?.decide(i, r.ours) }, theirs: { [weak self] in self?.decide(i, r.theirs) },
                                                   both: { [weak self] in self?.decide(i, r.ours + r.theirs) },
                                                   propose: { [weak self] in self?.decide(i, proposal?.resolution) },
                                                   reopen: { [weak self] in self?.decide(i, nil) }))
            }
        }

        /// Writes `text` into conflict `i` (nil opens it again). The result then has the keyboard, so that
        /// ⌘Z takes it back and typing goes on there.
        private func decide(_ i: Int, _ text: String?) {
            result.code.window?.makeFirstResponder(result.code)
            if let text { document.accept(i, text) } else { document.reopen(i) }
            result.code.setSelectedRange(NSRange(location: document.state.ranges[i].location, length: 0))
            document.current = i
        }

        private func decideAll(_ texts: [String]) {
            result.code.window?.makeFirstResponder(result.code)
            document.acceptAll(texts)
            result.code.setSelectedRange(NSRange(location: document.state.ranges[document.current].location, length: 0))
        }

        /// The sides stay where they are, so the button is still under the pointer; the result follows them.
        private func take(_ item: Int, _ yes: Bool, in pane: CodePane) {
            guard case let .change(k) = document.items[item] else { return }
            result.code.window?.makeFirstResponder(result.code)
            document.take(change: k, yes)
            scrolled(pane)
        }

        // MARK: Editing

        func undoManager(for view: NSTextView) -> UndoManager? { document.undo }

        func textDidChange(_ notification: Notification) {
            landed = nil
            result.colorEdited()
            refresh()
            if document.undo.isUndoing || document.undo.isRedoing { // it selects what it brought back, over the band
                DispatchQueue.main.async { [code = result.code] in code.setSelectedRange(NSRange(location: code.selectedRange().location, length: 0)) }
            }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard result.code.window?.firstResponder === result.code else { return }
            landed = nil
            let at = result.code.selectedRange().location
            if let i = document.state.ranges.firstIndex(where: { NSLocationInRange(at, $0) }), i != document.current { document.current = i }
        }

        private func holdsCaret(_ i: Int) -> Bool {
            result.code.window?.firstResponder === result.code && document.state.ranges.indices.contains(i)
                && NSLocationInRange(result.code.selectedRange().location, document.state.ranges[i])
        }

        // MARK: Scrolling

        private func land() {
            landed = result.scroll.contentView.bounds.height
            show(document.current, animated: false)
            scrolled(result)
        }

        /// The panes often get their size only after the file was opened: what is a quarter down is elsewhere then.
        private func resized() {
            guard landed != nil else { return }
            DispatchQueue.main.async { [weak self] in // the other panes are being laid out still
                guard let self, let landed = self.landed, self.result.scroll.contentView.bounds.height != landed else { return }
                self.land()
            }
        }

        /// Scrolls conflict `i` to the upper third of the result; the sides follow.
        private func show(_ i: Int, animated: Bool) {
            result.code.layoutManager?.ensureLayout(for: result.code.textContainer!)
            guard places.indices.contains(i), result.blocks.indices.contains(places[i]) else { return }
            let clip = result.scroll.contentView
            let block = result.blocks[places[i]]
            let y = min(max(0, block.minY - clip.bounds.height / 4), result.maxOffset)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.15 : 0
                (animated ? clip.animator() : clip).setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: y))
            }
            result.scroll.reflectScrolledClipView(clip)
        }

        private func scrolled(_ source: CodePane) {
            source.followScroll()
            guard !syncing, source.superview != nil else { return }
            syncing = true
            defer { syncing = false }
            for pane in panes where pane !== source {
                let clip = pane.scroll.contentView
                let y = Self.aligned(source.scroll.contentView.bounds.minY, from: source.track, to: pane.track)
                guard abs(clip.bounds.minY - y) > 0.5 || clip.bounds.minX != source.scroll.contentView.bounds.minX else { continue }
                clip.setBoundsOrigin(NSPoint(x: source.scroll.contentView.bounds.minX, y: y))
                pane.scroll.reflectScrolledClipView(clip)
                pane.followScroll()
            }
        }

        /// What a pane's scrolling needs to know: its height, how much of it is seen, and the edges of its conflicts.
        struct Track {
            var height: CGFloat, view: CGFloat
            var edges: [CGFloat]
            var maxOffset: CGFloat { max(0, height - view) }
        }

        /// The offset at which `to` shows what `from` shows at `offset`: what is a quarter down is level,
        /// which is where a conflict gone to begins. Near the ends of `from` the other goes to its own end.
        static func aligned(_ offset: CGFloat, from: Track, to: Track) -> CGFloat {
            guard from.edges.count == to.edges.count else { return min(offset, to.maxOffset) }
            let line = min(offset + from.view / 4, from.height)
            let a = [0] + from.edges + [from.height], b = [0] + to.edges + [to.height]
            let i = (1..<a.count).first { line < a[$0] } ?? a.count - 1
            let part = a[i] > a[i - 1] ? (line - a[i - 1]) / (a[i] - a[i - 1]) : 0
            let level = min(max(b[i - 1] + part * (b[i] - b[i - 1]) - to.view / 4, 0), to.maxOffset)
            let near = max(from.view / 4, 1), above = offset / near, below = (from.maxOffset - offset) / near
            if above < 1, above <= below { return level * max(above, 0) }
            if below < 1 { return to.maxOffset + (level - to.maxOffset) * max(below, 0) }
            return level
        }

        func splitView(_ split: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat {
            proposed + (split === outer ? 90 : 140)
        }

        func splitView(_ split: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt i: Int) -> CGFloat {
            proposed - (split === outer ? 90 : 140)
        }
    }
}

/// Panes of equal size until a divider is moved.
final class PaneSplit: NSSplitView {
    private var placed = false
    override var dividerColor: NSColor { .separatorColor }

    func even() { placed = false; needsLayout = true }

    override func layout() {
        super.layout()
        let count = arrangedSubviews.count, length = isVertical ? bounds.width : bounds.height
        guard !placed, count > 1, length > 100 else { return }
        placed = true
        for i in 1..<count { setPosition(length * CGFloat(i) / CGFloat(count), ofDividerAt: i - 1) }
        super.layout() // the lines drawn follow the panes only here
    }
}

// MARK: One pane

/// A title, line numbers and code, with the conflicts as tinted bands that have room for their actions on top,
/// and what only one side changed as quieter bands without.
final class CodePane: NSView, NSLayoutManagerDelegate {
    struct Title: Equatable { var role = "", name = "" }
    /// Takes this side for every conflict.
    struct AcceptAll {
        let label: LocalizedStringKey, help: LocalizedStringKey
        let key: KeyEquivalent
        let action: () -> Void
    }

    /// How a change that only one side made is drawn.
    struct Look: Equatable {
        /// The colour of the side that made it.
        let color: NSColor
        let taken: MergeDocument.Taken
        let shown: Bool
        /// The pane is that side's: the change can be taken and ignored here.
        let own: Bool
    }

    static let titleHeight: CGFloat = 26, actionHeight: CGFloat = 26
    let scroll = NSScrollView()
    let code: CodeView
    let marks = MarkStrip()
    private let gutter = GutterView()
    private let titleView: NSHostingView<PaneTitle>
    private let storage: NSTextStorage
    private let syntax: Syntax
    private let color: NSColor
    private var hosts: [Int: NSHostingView<AnyView>] = [:]
    /// Buttons of the changes in sight.
    private var buttons: [Int: (taken: MergeDocument.Taken, host: NSHostingView<AnyView>)] = [:]
    /// Takes the change at an item, or ignores it.
    var take: ((Int, Bool) -> Void)?
    var keyPressed: (() -> Void)?

    private let items: [MergeItem]
    /// Of each item, as is what follows.
    private(set) var ranges: [NSRange]
    private(set) var open: [Bool]?
    private(set) var current = 0
    private(set) var looks: [Look?] = []
    private var heights: [Int]?
    /// Each item's place in the code view, with its actions and padding.
    private(set) var blocks: [NSRect] = []
    /// Start of each line, and the items that begin on a line, by its start.
    private(set) var lineStarts: [Int] = [0]
    private var beginning: [Int: [Int]] = [:]
    /// The item whose last character is at an index, and how many lines each has.
    private var ending: [Int: Int] = [:]
    private var counts: [Int] = []
    /// Lines per item, which decide the space around them.
    private var shape: [Int] = []

    var all: AcceptAll?
    var title = Title() { didSet { if title != oldValue { titleView.rootView = PaneTitle(title: title, color: Color(nsColor: color), all: all) } } }

    /// `eol` makes the pane editable, with that line ending.
    init(storage: NSTextStorage, ranges: [NSRange], items: [MergeItem], syntax: Syntax, color: NSColor, eol: String? = nil) {
        (self.storage, self.ranges, self.items, self.syntax, self.color) = (storage, ranges, items, syntax, color)
        titleView = NSHostingView(rootView: PaneTitle(title: Title(), color: Color(nsColor: color)))
        code = CodeView(usingTextLayoutManager: false) // TextKit 1
        code.layoutManager?.replaceTextStorage(storage)
        let container = code.textContainer
        container?.widthTracksTextView = false
        container?.size = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        container?.lineFragmentPadding = 6
        super.init(frame: .zero)
        code.layoutManager?.delegate = self
        code.pane = self
        code.eol = eol
        code.isEditable = eol != nil
        code.setUp()
        scroll.documentView = code
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        gutter.pane = self
        marks.pane = self
        marks.isHidden = eol == nil
        for v in [scroll, gutter, marks, titleView] { addSubview(v) }
        clipsToBounds = true
        colorLines(in: NSRange(location: 0, length: storage.length))
        index()
    }

    required init?(coder: NSCoder) { fatalError("not used") }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let y = Self.titleHeight, h = max(0, bounds.height - y)
        let numbers = gutter.width(lines: lineStarts.count), strip: CGFloat = marks.isHidden ? 0 : 12
        titleView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: y)
        gutter.frame = NSRect(x: 0, y: y, width: numbers, height: h)
        scroll.frame = NSRect(x: numbers, y: y, width: max(0, bounds.width - numbers - strip), height: h)
        marks.frame = NSRect(x: bounds.width - strip, y: y, width: strip, height: h)
        code.minSize = scroll.contentSize
        code.sizeToFit()
        followScroll()
    }

    var maxOffset: CGFloat { max(0, code.frame.height - scroll.contentView.bounds.height) }
    var track: MergeEditor.Coordinator.Track { .init(height: max(code.frame.height, 1), view: scroll.contentView.bounds.height, edges: blocks.flatMap { [$0.minY, $0.maxY] }) }

    // MARK: Conflicts

    func lines(in i: Int) -> Int { counts[i] }

    private func count(_ range: NSRange) -> Int {
        let text = (storage.string as NSString).substring(with: range)
        guard !text.isEmpty else { return 0 }
        return text.utf8.reduce(0) { $0 + ($1 == 10 ? 1 : 0) } + (text.utf8.last == 10 ? 0 : 1)
    }

    func isConflict(_ i: Int) -> Bool { if case .conflict = items[i] { true } else { false } }
    private func actionHeight(_ i: Int) -> CGFloat { isConflict(i) ? Self.actionHeight : 0 }

    /// `heights`: how many lines each item is given at least.
    func arrange(ranges: [NSRange], heights: [Int]?, current: Int, open: [Bool]? = nil, looks: [Look?]) {
        (self.ranges, self.heights, self.current, self.open, self.looks) = (ranges, heights, current, open, looks)
        index()
        let now = ranges.indices.map { i in ranges[i].length == 0 ? -1 - pad(i) : pad(i) }
        if now != shape {
            shape = now
            code.layoutManager?.invalidateLayout(forCharacterRange: NSRange(location: 0, length: storage.length), actualCharacterRange: nil)
        }
        measure()
        needsLayout = true // the line numbers may need more room
        for v in [code, gutter, marks] { v.needsDisplay = true }
    }

    private func pad(_ i: Int) -> Int { max(0, (heights?[i] ?? 0) - lines(in: i)) }

    private func index() {
        let text = storage.string as NSString
        lineStarts = [0]
        var at = 0
        while at < text.length {
            at = NSMaxRange(text.lineRange(for: NSRange(location: at, length: 0)))
            if at < text.length || text.character(at: at - 1) == 10 { lineStarts.append(at) }
        }
        counts = ranges.map(count)
        ending = Dictionary(ranges.indices.filter { ranges[$0].length > 0 }.map { (NSMaxRange(ranges[$0]) - 1, $0) }, uniquingKeysWith: { a, _ in a })
        beginning = Dictionary(grouping: ranges.indices) { lineStarts[line(at: ranges[$0].location)] }
    }

    /// The line the character at `location` is on.
    func line(at location: Int) -> Int {
        var low = 0, high = lineStarts.count
        while high - low > 1 {
            let mid = (low + high) / 2
            if lineStarts[mid] <= location { low = mid } else { high = mid }
        }
        return low
    }

    /// Space above the line that starts at `start`: the actions, and all of a conflict without lines.
    private func space(above start: Int) -> CGFloat {
        (beginning[start] ?? []).reduce(0) { $0 + actionHeight($1) + (ranges[$1].length == 0 ? CGFloat(pad($1)) * DiffMetrics.rowHeight : 0) }
    }

    /// The line's rectangle without the space around it.
    func rect(ofLine n: Int) -> NSRect {
        let start = lineStarts[n]
        return NSRect(x: 0, y: fragment(at: start).minY + (start < storage.length ? space(above: start) : 0), width: code.bounds.width, height: DiffMetrics.rowHeight)
    }

    private func fragment(at location: Int) -> NSRect {
        guard let layout = code.layoutManager else { return .zero }
        let rect = location < storage.length ? layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: location), effectiveRange: nil) : layout.extraLineFragmentRect
        return rect.offsetBy(dx: 0, dy: code.textContainerOrigin.y)
    }

    private func measure() {
        guard let layout = code.layoutManager, let container = code.textContainer else { return }
        layout.ensureLayout(for: container)
        blocks = Array(repeating: .zero, count: ranges.count)
        for (start, all) in beginning {
            var y = fragment(at: start).minY
            for i in all.sorted() {
                var height = actionHeight(i) + CGFloat(pad(i)) * DiffMetrics.rowHeight
                if ranges[i].length > 0 { height = max(height, fragment(at: NSMaxRange(ranges[i]) - 1).maxY - y) }
                blocks[i] = NSRect(x: 0, y: y, width: 0, height: height)
                y += height
            }
        }
    }

    func layoutManager(_ layout: NSLayoutManager, paragraphSpacingBeforeGlyphAt glyph: Int, withProposedLineFragmentRect rect: NSRect) -> CGFloat {
        space(above: lineStarts[line(at: layout.characterIndexForGlyph(at: glyph))])
    }

    func layoutManager(_ layout: NSLayoutManager, paragraphSpacingAfterGlyphAt glyph: Int, withProposedLineFragmentRect rect: NSRect) -> CGFloat {
        let at = layout.characterIndexForGlyph(at: glyph)
        guard heights != nil, let i = ending[at] else { return 0 }
        return CGFloat(pad(i)) * DiffMetrics.rowHeight
    }

    // MARK: Actions

    func setActions(_ i: Int, _ view: some View) {
        let host = hosts[i] ?? NSHostingView(rootView: AnyView(EmptyView()))
        if hosts[i] == nil {
            host.sizingOptions = []
            code.addSubview(host)
            hosts[i] = host
        }
        host.rootView = AnyView(view.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading))
        placeActions()
    }

    /// The actions stay in sight when the code is scrolled sideways.
    private func placeActions() {
        let clip = scroll.contentView.bounds
        for (i, host) in hosts where blocks.indices.contains(i) {
            let frame = NSRect(x: clip.minX, y: blocks[i].minY, width: clip.width, height: Self.actionHeight)
            if host.frame != frame { host.frame = frame }
        }
        placeButtons(clip)
    }

    /// The buttons of a change are on its first line, at the right. A file can have hundreds of changes:
    /// only those in sight have buttons.
    private func placeButtons(_ clip: NSRect) {
        guard let take else { return }
        for i in looks.indices {
            guard let look = looks[i], look.own, look.shown, blocks.indices.contains(i), blocks[i].maxY > clip.minY, blocks[i].minY < clip.maxY else {
                buttons.removeValue(forKey: i)?.host.removeFromSuperview()
                continue
            }
            if buttons[i]?.taken != look.taken {
                let view = AnyView(ChangeActions(taken: look.taken, take: { take(i, true) }, ignore: { take(i, false) }))
                let host = buttons[i]?.host ?? NSHostingView(rootView: view)
                host.rootView = view
                if host.superview == nil { code.addSubview(host) }
                buttons[i] = (look.taken, host)
            }
            guard let host = buttons[i]?.host else { continue }
            let size = host.fittingSize
            let frame = NSRect(x: clip.maxX - size.width - 6, y: blocks[i].minY, width: size.width, height: DiffMetrics.rowHeight)
            if host.frame != frame { host.frame = frame }
        }
    }

    func followScroll() {
        placeActions()
        gutter.needsDisplay = true
    }

    /// Band of conflict `i`: open ones in the pane's colour, decided ones green, the current one stronger.
    /// A change has the colour of the side that made it, and none to speak of once it is ignored.
    func tint(_ i: Int) -> NSColor {
        if let look = looks.indices.contains(i) ? looks[i] : nil {
            guard look.shown else { return .clear }
            return look.taken == .no ? NSColor.labelColor.withAlphaComponent(0.05) : look.color.withAlphaComponent(look.own || open != nil ? 0.1 : 0.05)
        }
        let decided = open.map { !$0[i] } ?? false
        return (decided ? NSColor.Fill.green : color).withAlphaComponent(i == current ? 0.22 : 0.11)
    }

    func markColor(_ i: Int) -> NSColor { open.map { $0[i] } ?? true ? NSColor.Fill.orange : NSColor.Fill.green }

    // MARK: Colours

    private var edited: NSRange?
    fileprivate func willEdit(_ range: NSRange, length: Int) {
        let new = NSRange(location: range.location, length: length)
        edited = edited.map { NSUnionRange($0, new) } ?? new
    }

    /// Colours the lines changed since the last time; undo doesn't say which, so then it is all of them.
    func colorEdited() {
        let whole = NSRange(location: 0, length: storage.length)
        colorLines(in: code.undoManager?.isUndoing == true || code.undoManager?.isRedoing == true ? whole : edited.map { NSIntersectionRange($0, whole).length > 0 ? NSIntersectionRange($0, whole) : NSRange(location: min($0.location, whole.length), length: 0) } ?? whole)
        edited = nil
    }

    private func colorLines(in range: NSRange) {
        let text = storage.string as NSString
        storage.beginEditing()
        text.enumerateSubstrings(in: text.lineRange(for: range), options: .byLines) { [storage, syntax] line, at, enclosing, _ in
            guard let line else { return }
            let colored = NSMutableAttributedString(string: line, attributes: CodeView.attributes)
            syntax.color(colored, line: line)
            storage.setAttributes(CodeView.attributes, range: enclosing)
            colored.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: colored.length)) { color, part, _ in
                if let color { storage.addAttribute(.foregroundColor, value: color, range: NSRange(location: at.location + part.location, length: part.length)) }
            }
        }
        storage.endEditing()
    }
}

/// The text view of a pane. It has TextKit 1's layout manager, which can leave room above a line.
final class CodeView: NSTextView {
    weak var pane: CodePane?
    /// Line ending for new lines; nil in a pane that is only read.
    var eol: String?

    static let attributes: [NSAttributedString.Key: Any] = {
        let p = NSMutableParagraphStyle()
        (p.minimumLineHeight, p.maximumLineHeight) = (DiffMetrics.rowHeight, DiffMetrics.rowHeight)
        let metrics = DiffMetrics(digits: 3)
        p.tabStops = []
        p.defaultTabInterval = 4 * metrics.charWidth
        return [.font: DiffMetrics.textFont, .foregroundColor: NSColor.ottoText, .paragraphStyle: p, .baselineOffset: metrics.inset]
    }()

    func setUp() {
        isRichText = false
        allowsUndo = eol != nil
        isSelectable = true
        importsGraphics = false
        backgroundColor = .ottoPaper
        insertionPointColor = .ottoAccent
        typingAttributes = Self.attributes
        // Code is taken as typed.
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticTextCompletionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        inlinePredictionType = .no
        smartInsertDeleteEnabled = false
        isHorizontallyResizable = true
        isVerticallyResizable = true
        autoresizingMask = [.width]
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textContainerInset = NSSize(width: 0, height: 6)
    }

    // Where the first line has a conflict, the text begins below its actions. AppKit takes that room for
    // empty: it moves the text up by as much, and leaves it out of the height.
    override var textContainerOrigin: NSPoint { NSPoint(x: textContainerInset.width, y: textContainerInset.height) }

    override func setFrameSize(_ size: NSSize) {
        var size = size
        if let layoutManager, let textContainer {
            size.height = max(size.height, layoutManager.usedRect(for: textContainer).maxY + 2 * textContainerInset.height)
        }
        super.setFrameSize(size)
    }

    override func shouldChangeText(in range: NSRange, replacementString text: String?) -> Bool {
        guard super.shouldChangeText(in: range, replacementString: text) else { return false }
        if let text { pane?.willEdit(range, length: (text as NSString).length) }
        return true
    }

    /// A text view has no accessible children of its own; the conflicts' actions are.
    override func accessibilityChildren() -> [Any]? { (super.accessibilityChildren() ?? []) + subviews.filter { $0 is NSHostingView<AnyView> } }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        guard let window else { return super.accessibilityHitTest(point) }
        let at = convert(window.convertPoint(fromScreen: point), from: nil)
        return subviews.first { $0 is NSHostingView<AnyView> && $0.frame.contains(at) }?.accessibilityHitTest(point) ?? super.accessibilityHitTest(point)
    }

    override func keyDown(with event: NSEvent) {
        pane?.keyPressed?()
        super.keyDown(with: event)
    }

    override func insertNewline(_ sender: Any?) { insertText(eol ?? "\n", replacementRange: selectedRange()) }

    /// Plain text only, with the file's own line endings.
    override func paste(_ sender: Any?) {
        guard isEditable, let text = NSPasteboard.general.string(forType: .string) else { return }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
        breakUndoCoalescing()
        insertText(eol == "\r\n" ? lines.replacingOccurrences(of: "\n", with: "\r\n") : lines, replacementRange: selectedRange())
        breakUndoCoalescing()
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let pane else { return }
        for (i, block) in pane.blocks.enumerated() {
            let band = NSRect(x: rect.minX, y: block.minY, width: rect.width, height: block.height)
            guard band.maxY >= rect.minY - 1, band.minY <= rect.maxY + 1 else { continue }
            pane.tint(i).setFill()
            band.fill()
            if let look = pane.looks.indices.contains(i) ? pane.looks[i] : nil {
                if block.height == 0, look.shown { // nothing is left of it here: a line says where it was
                    look.color.withAlphaComponent(look.taken == .no ? 0.2 : 0.5).setFill()
                    NSRect(x: rect.minX, y: block.minY - 1, width: rect.width, height: 2).fill()
                }
                continue
            }
            let range = pane.ranges[i]
            if pane.open?[i] == true, range.length > 0, (string as NSString).substring(with: range).allSatisfy(\.isWhitespace) {
                let line = pane.rect(ofLine: pane.line(at: range.location))
                (String(localized: "Accept a side, or type here") as NSString).draw(
                    at: NSPoint(x: enclosingScrollView!.contentView.bounds.minX + 8, y: line.minY + 3),
                    withAttributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.tertiaryLabelColor])
            }
        }
    }
}

/// Line numbers beside the code; they stay when it scrolls sideways.
final class GutterView: NSView {
    weak var pane: CodePane?
    private let font = DiffMetrics(digits: 3).numberFont
    override var isFlipped: Bool { true }

    func width(lines: Int) -> CGFloat { DiffMetrics(digits: max(3, String(lines).count)).numberWidth + 8 }

    override func draw(_ dirty: NSRect) {
        guard let pane, let layout = pane.code.layoutManager, let container = pane.code.textContainer else { return }
        NSColor.ottoPaper.setFill()
        bounds.fill()
        let seen = pane.scroll.contentView.bounds
        for (i, block) in pane.blocks.enumerated() where block.maxY >= seen.minY && block.minY <= seen.maxY {
            let band = NSRect(x: 0, y: block.minY - seen.minY, width: bounds.width, height: block.height)
            pane.tint(i).setFill()
            band.fill()
            if let look = pane.looks.indices.contains(i) ? pane.looks[i] : nil, look.shown, look.taken != .no, look.own || pane.open != nil {
                look.color.withAlphaComponent(0.6).setFill()
                NSRect(x: 0, y: band.minY - (band.height == 0 ? 1 : 0), width: 3, height: max(2, band.height)).fill()
            }
            if i == pane.current {
                NSColor.ottoAccent.setFill()
                NSRect(x: 0, y: band.minY, width: 3, height: band.height).fill()
            }
        }
        let glyphs = layout.glyphRange(forBoundingRect: seen, in: container)
        let first = pane.line(at: layout.characterIndexForGlyph(at: glyphs.location))
        for n in first..<pane.lineStarts.count {
            let line = pane.rect(ofLine: n)
            if line.minY > seen.maxY { break }
            let number = String(n + 1) as NSString
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.tertiaryLabelColor]
            let size = number.size(withAttributes: attributes)
            number.draw(at: NSPoint(x: bounds.width - 10 - size.width, y: line.minY - seen.minY + ((line.height - size.height) / 2).rounded()), withAttributes: attributes)
        }
    }
}

/// Where the conflicts are in the whole file, beside the scroll bar. A click goes there.
final class MarkStrip: NSView {
    weak var pane: CodePane?
    var go: (Int) -> Void = { _ in }
    override var isFlipped: Bool { true }

    private func mark(_ i: Int) -> NSRect {
        guard let pane else { return .zero }
        let scale = bounds.height / max(pane.code.frame.height, bounds.height, 1)
        return NSRect(x: 3, y: pane.blocks[i].minY * scale, width: bounds.width - 6, height: max(4, pane.blocks[i].height * scale))
    }

    override func draw(_ dirty: NSRect) {
        NSColor.ottoPaper.setFill()
        bounds.fill()
        guard let pane else { return }
        for i in pane.blocks.indices where pane.isConflict(i) {
            pane.markColor(i).withAlphaComponent(i == pane.current ? 1 : 0.6).setFill()
            NSBezierPath(roundedRect: mark(i), xRadius: 2, yRadius: 2).fill()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let y = convert(event.locationInWindow, from: nil).y
        if let i = pane?.blocks.indices.filter({ pane?.isConflict($0) == true }).min(by: { abs(mark($0).midY - y) < abs(mark($1).midY - y) }) { go(i) }
    }
}

// MARK: Titles and actions

struct PaneTitle: View {
    let title: CodePane.Title
    let color: Color
    var all: CodePane.AcceptAll?

    var body: some View {
        HStack(spacing: 6) {
            Text(title.role).fontWeight(.semibold)
            if !title.name.isEmpty {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(title.name).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if let all {
                Button(all.label, action: all.action)
                    .buttonStyle(InlineAction())
                    .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .keyboardShortcut(all.key, modifiers: [.command, .option])
                    .help(all.help)
            }
        }
        .font(.caption)
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .ottoPaper))
        .overlay(alignment: .bottom) { Color(nsColor: .separatorColor).frame(height: 1) }
    }
}

/// Small text buttons in a conflict's band: quiet until the pointer is on them.
private struct InlineAction: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Quiet(configuration: configuration) }

    private struct Quiet: View {
        let configuration: Configuration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(.primary.opacity(configuration.isPressed ? 0.2 : hovering ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

private struct SideActions: View {
    let primary: LocalizedStringKey
    /// The result has these lines.
    let taken: Bool
    let bothHelp: LocalizedStringKey
    let take: () -> Void
    let both: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            Button(action: take) {
                HStack(spacing: 4) {
                    if taken { Image(systemName: "checkmark") }
                    Text(primary)
                }
            }
            .help("Take these lines into the result")
            Button("Accept Both", action: both).foregroundStyle(.secondary).help(bothHelp)
        }
        .buttonStyle(InlineAction())
        .padding(.leading, 2)
    }
}

/// Beside a change only one side made: whether the result has it.
private struct ChangeActions: View {
    let taken: MergeDocument.Taken
    let take: () -> Void, ignore: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            if taken != .yes {
                Button("Take", systemImage: "arrow.down", action: take).help("Take this change into the result")
            }
            if taken != .no {
                Button("Ignore", systemImage: "xmark", action: ignore).help("Leave this change out of the result")
            }
        }
        .labelStyle(.titleAndIcon)
        .buttonStyle(InlineAction())
        .foregroundStyle(.secondary)
        .background(Color(nsColor: .ottoPaper), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        .fixedSize()
    }
}

private struct ResultActions: View {
    let number: Int, count: Int
    let open: Bool
    /// Whitespace is ignored, and there is nothing else to it.
    let spaceOnly: Bool
    let proposal: Proposal?
    let proposalTaken: Bool
    let ours: () -> Void, theirs: () -> Void, both: () -> Void, propose: () -> Void, reopen: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: open ? "circle.dashed" : "checkmark.circle.fill").foregroundStyle(open ? Color.orange : .green)
                Text("Conflict \(number) of \(count)").lineLimit(1).fixedSize()
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 6)
            if open {
                Button("Accept Current", action: ours)
                Button("Accept Incoming", action: theirs)
                Button("Accept Both", action: both).help("Both, current first")
            } else {
                Button("Reopen", action: reopen).foregroundStyle(.secondary)
                    .help("Empty the result and count this conflict as open again")
            }
            if open, spaceOnly {
                Text("Only whitespace").font(.caption).foregroundStyle(.secondary).lineLimit(1).fixedSize().padding(.horizontal, 6)
                    .help("Take Non-Conflicting decides this one too")
            }
            if let proposal { ai(proposal) }
        }
        .buttonStyle(InlineAction())
        .padding(.leading, 2)
    }

    @ViewBuilder private func ai(_ p: Proposal) -> some View {
        if p.error == PoolRebuild.notInOldPool {
            Text(PoolRebuild.notInOldPool).font(.caption).foregroundStyle(.secondary).lineLimit(1).padding(.horizontal, 6)
        } else if p.explanation == PoolRebuild.fromOldPool {
            if p.resolution != nil, !proposalTaken {
                Button(action: propose) { Label("Use Old Resolution", systemImage: "clock.arrow.circlepath") }
            }
            Text(p.explanation).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).padding(.horizontal, 6).help(p.explanation)
        } else if let error = p.error {
            Label("AI couldn't resolve this one: \(error)", systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange).lineLimit(1).help(error)
        } else {
            if p.resolution != nil, !proposalTaken {
                Button(action: propose) { Label("Use AI Proposal", systemImage: "sparkles") }
            }
            let (text, color): (LocalizedStringKey, Color) = switch p.confidence {
            case .high: ("AI: high confidence", .green)
            case .medium: ("AI: medium confidence", .orange)
            case .low: ("AI: low confidence, review carefully", .red)
            }
            Text(text).font(.caption.weight(.medium)).foregroundStyle(color).lineLimit(1).padding(.horizontal, 6)
            if !p.explanation.isEmpty {
                Text(p.explanation).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).help(p.explanation)
            }
        }
    }
}

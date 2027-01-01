import AppKit
import OttoCore
import SwiftUI
import Testing
@testable import Otto

/// The merge result as text: what is accepted and typed, undo, and where the conflicts are meanwhile.
@MainActor struct MergeDocumentTests {
    nonisolated static func region(_ ours: String, _ theirs: String) -> ConflictRegion {
        ConflictRegion(ours: ours, base: nil, theirs: theirs, oursLabel: "HEAD", theirsLabel: "feature", before: "", after: "")
    }

    /// "a", a conflict, "b", a conflict that their side deleted, "c" without a line ending.
    nonisolated static func file(eol: String = "\n") -> ConflictFile {
        let texts = ["a\(eol)", "b\(eol)", "c"], regions = [region("o1\(eol)o2\(eol)", "t1\(eol)"), region("o3\(eol)", "")]
        return ConflictFile(source: texts.joined(), texts: texts, regions: regions)
    }

    /// The document in the editor the app shows it in.
    static func editor(_ file: ConflictFile = file()) -> (MergeDocument, MergeEditor.Coordinator) {
        let d = MergeDocument(path: "f.ts", file: file)
        d.undo.groupsByEvent = false // no run loop here
        let c = MergeEditor.Coordinator(d)
        c.outer.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        c.update(labels: ("main", "feature"), proposals: nil, showBase: false)
        c.outer.layoutSubtreeIfNeeded()
        return (d, c)
    }

    private func step(_ d: MergeDocument, _ work: () -> Void) {
        d.undo.beginUndoGrouping()
        work()
        d.undo.endUndoGrouping()
    }

    @Test func acceptedSidesAreTheTextAndUndoOpensTheConflictAgain() {
        let (d, _) = Self.editor()
        #expect(d.text == "a\n\nb\n\nc" && d.state.left == 2)
        step(d) { d.accept(0, "o1\no2\n") }
        #expect(d.text == "a\no1\no2\nb\n\nc" && d.state.open == [false, true])
        step(d) { d.accept(1, "") }
        #expect(d.text == "a\no1\no2\nb\nc" && d.state.left == 0)
        d.undo.undo()
        #expect(d.state.open == [false, true] && d.content(1) == "\n")
        d.undo.undo()
        #expect(d.text == "a\n\nb\n\nc" && d.state.left == 2)
        d.undo.redo()
        d.undo.redo()
        #expect(d.text == "a\no1\no2\nb\nc" && d.state.left == 0 && d.content(0) == "o1\no2\n")
    }

    @Test func aDecisionCanBeChangedAlsoFromNothing() {
        let (d, _) = Self.editor()
        step(d) { d.accept(1, "") }
        step(d) { d.accept(1, "o3\n") }
        #expect(d.text == "a\n\nb\no3\nc" && d.content(1) == "o3\n")
        step(d) { d.reopen(1) }
        #expect(d.text == "a\n\nb\n\nc" && d.state.open == [true, true])
    }

    @Test func oneSideForEveryConflictIsOneStep() {
        let (d, c) = Self.editor()
        step(d) { c.result.code.insertText("mine\n", replacementRange: NSRange(location: d.state.ranges[0].location, length: 0)) }
        let before = (d.text, d.state)
        d.acceptAll(d.file.regions.map(\.theirs))
        #expect(d.text == "a\nt1\nb\nc" && d.state.left == 0)
        d.undo.undo()
        #expect(d.text == before.0 && d.state == before.1)
        d.undo.redo()
        step(d) { d.accept(1, "o3\n") } // each can still be changed
        #expect(d.text == "a\nt1\nb\no3\nc" && d.state.left == 0)
    }

    @Test func typingDecidesAConflictAndEditsElsewhereDoNot() {
        let (d, c) = Self.editor()
        let view = c.result.code
        step(d) { view.insertText("first ", replacementRange: NSRange(location: 0, length: 0)) }
        #expect(d.state.left == 2 && d.content(0) == "\n")
        step(d) { view.insertText("x", replacementRange: NSRange(location: d.state.ranges[0].location, length: 0)) }
        #expect(d.text == "first a\nx\nb\n\nc" && d.state.open == [false, true] && d.content(0) == "x\n")
        d.undo.undo()
        #expect(d.state.open == [true, true])
        d.undo.undo()
        #expect(d.text == "a\n\nb\n\nc")
    }

    @Test func deletingAnEmptyLineDoesNotDecideAConflict() {
        let (d, c) = Self.editor()
        step(d) { c.result.code.insertText("", replacementRange: d.state.ranges[0]) }
        #expect(d.text == "a\nb\n\nc" && d.state.left == 2)
        step(d) { d.accept(0, "t1\n") }
        #expect(d.text == "a\nt1\nb\n\nc")
    }

    @Test func replacingEverythingAndUndoingItKeepsTheConflictsInPlace() {
        let (d, c) = Self.editor()
        step(d) { d.accept(0, "t1\n") }
        let before = d.state
        step(d) { c.result.code.insertText("new", replacementRange: NSRange(location: 0, length: d.storage.length)) }
        #expect(d.text == "new" && d.state.left == 0)
        d.undo.undo()
        #expect(d.state == before)
    }

    @Test func linesKeepTheFilesEndings() {
        let (d, c) = Self.editor(Self.file(eol: "\r\n"))
        c.result.code.setSelectedRange(NSRange(location: 1, length: 0))
        step(d) { c.result.code.insertNewline(nil) }
        #expect(Array(d.text.utf8) == Array("a\r\n\r\n\r\nb\r\n\r\nc".utf8))
    }

    @Test func proposalsFillOpenConflictsOnce() {
        let (d, _) = Self.editor()
        let p = [Proposal(resolution: "ai\n", explanation: "", confidence: .high, error: nil), Proposal(resolution: nil, explanation: "", confidence: .low, error: "no")]
        let id = UUID()
        step(d) { d.fill((p, id)) }
        #expect(d.text == "a\nai\nb\n\nc" && d.state.open == [false, true])
        step(d) { d.reopen(0) }
        d.fill((p, id))
        #expect(d.state.left == 2)
        step(d) { d.fill((p, UUID())) } // asked again, and the answer is the same
        #expect(d.text == "a\nai\nb\n\nc" && d.state.open == [false, true])
    }

    /// In a window with SwiftUI around it, where each change draws the panes again.
    @Test func undoAndRedoInAWindow() async throws {
        let d = MergeDocument(path: "f.ts", file: Self.file())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MergeEditor(document: d, labels: ("main", "feature"), proposals: nil, showBase: false))
        func settle() async { try? await Task.sleep(for: .milliseconds(60)) }
        #expect(await RepoModelTests().until { d.view != nil })
        let first = d.view
        window.makeFirstResponder(first)
        d.accept(0, "o1\n")
        await settle()
        first?.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        await settle()
        #expect(d.text == "xa\no1\nb\n\nc")
        d.undo.undo()
        await settle()
        #expect(d.undo.canRedo && d.undo.canUndo)
        d.undo.undo()
        await settle()
        #expect(d.text == "a\n\nb\n\nc" && d.state.left == 2 && d.undo.canRedo)
        #expect(first?.selectedRange().length == 0)
        d.undo.redo()
        await settle()
        d.undo.redo()
        #expect(d.text == "xa\no1\nb\n\nc" && d.state.open == [false, true])

        // Another file was looked at: a new editor goes on with the same text and its undo.
        window.contentView = NSHostingView(rootView: MergeEditor(document: d, labels: ("main", "feature"), proposals: nil, showBase: true))
        #expect(await RepoModelTests().until { d.view != nil && d.view !== first })
        #expect(first !== d.view && d.view?.string == d.text)
        d.undo.undo()
        #expect(d.text == "a\no1\nb\n\nc" && d.undo.canUndo)
        d.undo.undo()
        #expect(d.text == "a\n\nb\n\nc" && d.state.left == 2)
    }

    @Test func showingTheBaseKeepsThePlaceAndMovesTheDividers() async throws {
        let lines = (1...200).map { "line \($0)\n" }.joined()
        let region = ConflictRegion(ours: "o\n", base: "b\n", theirs: "t\n", oursLabel: "HEAD", theirsLabel: "feature", before: "", after: "")
        let d = MergeDocument(path: "f.ts", file: ConflictFile(source: "", texts: [lines, lines], regions: [region]))
        func editor(_ base: Bool) -> MergeEditor { MergeEditor(document: d, labels: ("main", "feature"), proposals: nil, showBase: base) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: editor(false))
        window.contentView = host
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        // The editor goes to the conflict once it is laid out, which takes a busy machine a while.
        #expect(await RepoModelTests().until {
            guard let view = d.view as? CodeView, let clip = view.enclosingScrollView?.contentView, let block = view.pane?.blocks.first else { return false }
            return clip.bounds.height > 200 && clip.bounds.minY > 1000 && abs(block.minY - clip.bounds.minY - clip.bounds.height / 4) <= 1
        })
        let place = try #require(d.view?.enclosingScrollView).contentView.bounds.minY
        for base in [true, false] {
            host.rootView = editor(base)
            #expect(await RepoModelTests().until {
                all(host).compactMap { $0 as? PaneSplit }.first { $0.isVertical }?.arrangedSubviews.count == (base ? 3 : 2)
            })
            try await Task.sleep(for: .milliseconds(200)) // a jump would come after the pane
            let top = try #require(all(host).compactMap { $0 as? PaneSplit }.first { $0.isVertical })
            let panes = top.arrangedSubviews.compactMap { $0 as? CodePane }
            #expect(panes.count == (base ? 3 : 2))
            #expect(d.view?.enclosingScrollView?.contentView.bounds.minY == place)
            #expect(panes.allSatisfy { abs($0.blocks[0].minY - $0.scroll.contentView.bounds.minY - (panes[0].blocks[0].minY - panes[0].scroll.contentView.bounds.minY)) <= 1 })
            #expect(panes[0].scroll.contentView.bounds.minY > 1000)
            // AppKit draws each divider as a layer of its own.
            let lines = (top.layer?.sublayers ?? []).filter { $0.frame.width == 1 }.map(\.frame.minX).sorted()
            #expect(lines == panes.dropLast().map(\.frame.maxX))
        }
    }

    @Test func theSidesHaveShortcuts() async throws {
        let d = MergeDocument(path: "f.ts", file: Self.file())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MergeEditor(document: d, labels: ("main", "feature"), proposals: nil, showBase: false))
        #expect(await RepoModelTests().until { d.view != nil })
        try await Task.sleep(for: .milliseconds(60))
        func press(_ key: Int, _ code: UInt16) throws {
            let text = String(UnicodeScalar(key)!)
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .option, .function, .numericPad], timestamp: 0, windowNumber: window.windowNumber,
                                                      context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            #expect(window.performKeyEquivalent(with: event))
        }
        try press(NSLeftArrowFunctionKey, 123)
        #expect(d.text == "a\no1\no2\nb\no3\nc")
        try press(NSRightArrowFunctionKey, 124)
        #expect(d.text == "a\nt1\nb\nc" && d.state.left == 0)
    }

    /// An edit that overlaps a conflict's edge, or two conflicts without text between them.
    @Test func rangesFollowEditsAtTheirEdges() {
        func edited(_ old: NSRange, _ length: Int) -> MergeState {
            var s = MergeState(ranges: [NSRange(location: 10, length: 5), NSRange(location: 15, length: 5)], open: [true, true])
            s.edited(old, length: length, blank: false)
            return s
        }
        #expect(edited(NSRange(location: 8, length: 4), 1).ranges == [NSRange(location: 9, length: 3), NSRange(location: 12, length: 5)])
        #expect(edited(NSRange(location: 15, length: 0), 2) == MergeState(ranges: [NSRange(location: 10, length: 5), NSRange(location: 15, length: 7)], open: [true, false]))
        #expect(edited(NSRange(location: 20, length: 3), 9) == MergeState(ranges: [NSRange(location: 10, length: 5), NSRange(location: 15, length: 5)], open: [true, true]))
        #expect(edited(NSRange(location: 12, length: 6), 1).ranges == [NSRange(location: 10, length: 3), NSRange(location: 13, length: 2)])
    }

    /// The actions are above a conflict's first line, also where nothing is above that.
    @Test(arguments: ["", "b\n", (1...200).map { "line \($0)\n" }.joined()], ["o1\no2\n", ""])
    func aConflictOnTheFirstLineHasRoomForItsActions(rest: String, ours: String) throws {
        let (d, c) = Self.editor(ConflictFile(source: "", texts: ["", rest], regions: [Self.region(ours, "t1\n")]))
        func check(_ note: Comment) throws {
            c.outer.layoutSubtreeIfNeeded()
            for pane in [c.ours, c.theirs, c.result] {
                let block = try #require(pane.blocks.first)
                #expect(block.minY == pane.code.textContainerInset.height, note)
                #expect(block.height >= CodePane.actionHeight, note)
                let layout = try #require(pane.code.layoutManager), container = try #require(pane.code.textContainer)
                layout.ensureLayout(for: container)
                // The text itself is where the band says, and its end can be scrolled to.
                if pane.ranges[0].length > 0 { #expect(pane.rect(ofLine: 0).minY == block.minY + CodePane.actionHeight, note) }
                #expect(pane.code.frame.height >= pane.code.textContainerOrigin.y + layout.usedRect(for: container).maxY, note)
            }
            #expect(c.ours.blocks.map(\.height) == c.theirs.blocks.map(\.height), note)
        }
        try check("open")
        step(d) { d.accept(0, "t1\n") }
        try check("decided")
    }

    @Test func theSidesStayLevelAndPanesReachTheirEndsTogether() {
        let (_, c) = Self.editor()
        #expect(c.ours.blocks.map(\.minY) == c.theirs.blocks.map(\.minY))
        #expect(c.ours.blocks.map(\.height) == c.theirs.blocks.map(\.height))
        #expect(c.ours.blocks.allSatisfy { $0.height > CodePane.actionHeight })
        typealias C = MergeEditor.Coordinator
        let long = C.Track(height: 2000, view: 200, edges: [800, 1300]), short = C.Track(height: 1550, view: 400, edges: [800, 850])
        #expect(C.aligned(0, from: long, to: short) == 0 && C.aligned(0, from: short, to: long) == 0)
        #expect(C.aligned(1800, from: long, to: short) == 1150 && C.aligned(1150, from: short, to: long) == 1800)
        // A conflict's first line a quarter down is so in both, however long it is.
        #expect(C.aligned(750, from: long, to: short) == 700 && C.aligned(700, from: short, to: long) == 750)
    }

    // MARK: What only one side changed

    /// Ours changed the first line, theirs put one in behind the conflict and took one out, and ours indented the last.
    nonisolated static func changed(_ region: ConflictRegion = region("o1\no2\n", "t1\n")) -> ConflictFile {
        let texts = ["ONE\nx\n", "new\ny\nz\n  end\n"]
        return ConflictFile(source: texts.joined(), texts: texts, regions: [region], changes: [
            SideChange(side: .ours, text: 0, at: 0, before: "1\n", after: "ONE\n"),
            SideChange(side: .theirs, text: 1, at: 0, before: "", after: "new\n"),
            SideChange(side: .theirs, text: 1, at: 6, before: "gone\n", after: ""),
            SideChange(side: .ours, text: 1, at: 8, before: "end\n", after: "  end\n"),
        ])
    }

    @Test func eachSideIsShownAsItIsAndTheyStayLevel() {
        let (d, c) = Self.editor(Self.changed())
        #expect(d.text == "ONE\nx\n\nnew\ny\nz\n  end\n" && d.state.left == 1)
        #expect(c.ours.code.string == "ONE\nx\no1\no2\ny\ngone\nz\n  end\n")
        #expect(c.theirs.code.string == "1\nx\nt1\nnew\ny\nz\nend\n")
        #expect(c.ours.blocks.map(\.minY) == c.theirs.blocks.map(\.minY))
        #expect(c.ours.blocks.map(\.height) == c.theirs.blocks.map(\.height))
        let row = DiffMetrics.rowHeight
        #expect(c.ours.blocks.map(\.height) == [row, CodePane.actionHeight + 2 * row, row, row, row])
        #expect(c.result.blocks[3].height == 0)
    }

    @Test func allChangesAreIgnoredAndTakenInOneStepWithoutTheConflict() {
        let (d, _) = Self.editor(Self.changed())
        let whole = d.text
        d.takeAll(false, ignoringSpace: false)
        #expect(d.text == "1\nx\n\ny\ngone\nz\nend\n" && d.state.open == [true] && d.content(0) == "\n")
        #expect(d.pending(false, ignoringSpace: false).isEmpty)
        d.undo.undo()
        #expect(d.text == whole && d.pending(true, ignoringSpace: false).isEmpty)
        d.undo.redo()
        d.takeAll(true, from: .theirs, ignoringSpace: false)
        #expect(d.text == "1\nx\n\nnew\ny\nz\nend\n")
        d.takeAll(true, ignoringSpace: false)
        #expect(d.text == whole && d.state.left == 1)
        step(d) { d.accept(0, "") } // the conflict and the change behind it then begin at the same place
        step(d) { d.take(change: 1, false) }
        step(d) { d.take(change: 1, true) }
        step(d) { d.accept(0, "t1\n") }
        #expect(d.text == "ONE\nx\nt1\nnew\ny\nz\n  end\n" && d.content(0) == "t1\n" && d.taken(1) == .yes)
    }

    @Test func aChangeEditedByHandIsLeftAlone() {
        let (d, c) = Self.editor(Self.changed())
        step(d) { c.result.code.insertText("my ", replacementRange: NSRange(location: 0, length: 0)) }
        #expect(d.taken(0) == .edited && d.state.left == 1)
        d.takeAll(false, ignoringSpace: false)
        #expect(d.text == "my ONE\nx\n\ny\ngone\nz\nend\n")
        step(d) { d.take(change: 0, false) } // its own button still does
        #expect(d.text == "1\nx\n\ny\ngone\nz\nend\n")
    }

    @Test func whitespaceCanBeLeftOutOfIt() {
        let (d, c) = Self.editor(Self.changed(Self.region("if a {\n", "  if a  {\n\n")))
        #expect(d.marked(ignoringSpace: false) == [0, 1, 2, 3] && d.marked(ignoringSpace: true) == [0, 1, 2])
        #expect(d.pending(true, ignoringSpace: false).isEmpty)
        c.update(labels: ("main", "feature"), proposals: nil, showBase: false, ignoreSpace: true)
        #expect(d.state.left == 1) // looking away decides nothing
        d.takeAll(true, ignoringSpace: true)
        #expect(d.state.left == 0 && d.content(0) == "if a {\n")
        d.takeAll(false, ignoringSpace: true)
        #expect(d.text == "1\nx\nif a {\ny\ngone\nz\n  end\n") // what isn't shown isn't touched
    }

    @Test func aSideThatChangedOnlyWhitespaceGivesWay() {
        func resolved(_ ours: String, _ base: String?, _ theirs: String) -> String? {
            Whitespace.resolution(ConflictRegion(ours: ours, base: base, theirs: theirs, oursLabel: "", theirsLabel: "", before: "", after: ""))
        }
        #expect(resolved("\ta\n", "a\n", "b\n") == "b\n" && resolved("b\n", "a\n", "a \n") == "b\n")
        #expect(resolved("\ta\n", nil, "b\n") == nil && resolved("c\n", "a\n", "b\n") == nil)
        #expect(resolved("a\r\n", nil, "a\n") == "a\r\n")
        #expect(resolved("// a\nb\n", nil, "// a b\n") == nil) // a line break can mean something
    }

    @Test func onlyChangesInSightHaveButtons() {
        let lines = (0..<300).map { "line \($0)\n" }
        var at = 0
        let changes = lines.map { line in
            defer { at += (line as NSString).length }
            return SideChange(side: .theirs, text: 0, at: UInt32(at), before: "old\n", after: line)
        }
        let (_, c) = Self.editor(ConflictFile(source: "", texts: [lines.joined(), ""], regions: [Self.region("o\n", "t\n")], changes: changes))
        func buttons(_ pane: CodePane) -> [NSView] { pane.code.subviews.filter { $0 is NSHostingView<AnyView> && $0.frame.height == DiffMetrics.rowHeight } }
        #expect((1..<40).contains(buttons(c.theirs).count) && buttons(c.ours).isEmpty && buttons(c.result).isEmpty)
    }

    /// A window often gets its size after the file was opened.
    @Test func theFirstConflictIsAQuarterDownAlsoWhenTheWindowGrows() async throws {
        let lines = (1...200).map { "line \($0)\n" }.joined()
        let d = MergeDocument(path: "f.ts", file: ConflictFile(source: "", texts: [lines, lines], regions: [Self.region("o\n", "t\n")]))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MergeEditor(document: d, labels: ("main", "feature"), proposals: nil, showBase: false))
        #expect(await RepoModelTests().until { (d.view?.enclosingScrollView?.contentView.bounds.minY ?? 0) > 1000 })
        window.setContentSize(NSSize(width: 900, height: 800))
        let view = try #require(d.view as? CodeView), clip = try #require(view.enclosingScrollView).contentView
        #expect(await RepoModelTests().until { clip.bounds.height > 300 && abs(view.pane!.blocks[0].minY - clip.bounds.minY - clip.bounds.height / 4) <= 1 })

        // Once somebody went elsewhere, it stays there.
        let before = clip.bounds.minY, key = String(UnicodeScalar(NSPageDownFunctionKey)!)
        window.makeFirstResponder(view)
        view.keyDown(with: try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function], timestamp: 0, windowNumber: window.windowNumber,
                                                         context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 121)))
        #expect(await RepoModelTests().until { clip.bounds.minY > before + 200 })
        window.setContentSize(NSSize(width: 900, height: 600))
        try await Task.sleep(for: .milliseconds(200))
        #expect(clip.bounds.minY > before + 200)
    }
}

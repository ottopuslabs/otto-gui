import AppKit
import OttoCore
import SwiftUI
import Testing
@testable import Otto

/// Reviews in the window, with a script for an agent.
@MainActor @Suite(.serialized) struct ReviewTests {
    private let base = RepoModelTests()

    private func agent(_ folder: RepoModelTests.Folder, _ body: String) -> AgentKind {
        let script = folder.url.appending(path: "agent.sh")
        try! "#!/bin/sh\ncat > /dev/null\ncase \"$OTTO_SCHEMA\" in *confirmed*) echo '{\"confirmed\":[1,2]}'; exit;; esac\n\(body)\n".write(to: script, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return .custom(command: script.path)
    }

    private func answer(_ comments: [(String, Int, String)]) -> String {
        let list = comments.map { #"{"path":"\#($0.0)","line":\#($0.1),"start_line":\#($0.1),"side":"new","severity":"high","title":"\#($0.2)","body":"b","suggestion":""}"# }
        return "cat <<'JSON'\n{\"comments\":[\(list.joined(separator: ","))]}\nJSON"
    }

    @Test func suggestionsAreKeptEditedAndDismissed() async {
        let folder = RepoModelTests.Folder()
        let a = folder.repo("a", file: "one.txt")
        a.write("b.txt"); a.write("c.txt")
        let model = RepoModel()
        model.installedAgents = [agent(folder, "exit 1")] // before open: it would look for real ones, and CI has none
        model.open(a.path, remember: false)
        #expect(await base.until { model.rows.count == 2 })
        model.review(with: agent(folder, answer([("b.txt", 1, "first"), ("c.txt", 1, "second")])))
        #expect(model.reviews[.uncommitted]?.running == true)
        #expect(await base.until { model.reviews[.uncommitted]?.running == false })
        #expect(model.suggestions(for: "b.txt").map(\.comment.title) == ["first"])

        model.stepSuggestion(-1)
        #expect(model.selected?.path == "c.txt" && model.revealed == model.suggestions(for: "c.txt").first?.id)
        model.stepSuggestion(1)
        #expect(model.selected?.path == "b.txt", "goes round")

        let first = model.suggestions(for: "b.txt")[0]
        model.keep(first.id)
        #expect(model.suggestions(for: "b.txt")[0].state == .kept)
        model.keep(first.id)
        #expect(model.suggestions(for: "b.txt")[0].state == .open)
        var words = first.comment
        words.title = "better words"
        model.edit(first.id, words)
        #expect(model.suggestions(for: "b.txt")[0].comment.title == "better words" && model.suggestions(for: "b.txt")[0].state == .kept)
        model.dismiss(model.suggestions(for: "c.txt")[0].id)
        #expect(model.reviews[.uncommitted]?.items.count == 1)

        // Another repository has none of it.
        model.open(folder.repo("other", file: "x.txt").path, remember: false)
        #expect(model.reviews.isEmpty)
    }

    @Test func aFailedOrStoppedReviewLeavesWhatWasThere() async {
        let folder = RepoModelTests.Folder()
        let a = folder.repo("a", file: "one.txt")
        a.write("b.txt")
        let model = RepoModel()
        model.installedAgents = [agent(folder, "exit 1")] // before open: it would look for real ones, and CI has none
        model.open(a.path, remember: false)
        #expect(await base.until { model.rows.count == 1 })
        model.review(with: agent(folder, answer([("b.txt", 1, "first")])))
        #expect(await base.until { model.reviews[.uncommitted]?.running == false })
        model.review(with: agent(folder, "exit 1"))
        #expect(await base.until { model.alert != nil })
        #expect(model.suggestions(for: "b.txt").count == 1)

        model.review(with: agent(folder, "sleep 1\n" + answer([("b.txt", 1, "late")])))
        let running = model.reviews[.uncommitted]?.stop
        model.closeReview()
        #expect(running?.stopped() == true)
        try? await Task.sleep(for: .seconds(2))
        #expect(model.reviews[.uncommitted] == nil)
    }

    @Test func filesWithTheMostSeriousSuggestionsComeFirst() async {
        let folder = RepoModelTests.Folder()
        let a = folder.repo("a", file: "one.txt")
        a.write("b.txt"); a.write("c.txt"); a.write("d.txt")
        let model = RepoModel()
        model.installedAgents = [agent(folder, "exit 1")]
        model.open(a.path, remember: false)
        #expect(await base.until { model.rows.count == 3 })
        let set = model.bySeverity
        defer { model.bySeverity = set }
        model.bySeverity = true
        model.review(with: agent(folder, answer([("b.txt", 1, "small"), ("d.txt", 1, "big")])
            .replacingOccurrences(of: #""high","title":"small""#, with: #""low","title":"small""#)))
        #expect(await base.until { model.reviews[.uncommitted]?.running == false })
        #expect(model.listed.map(\.path) == ["d.txt", "b.txt", "c.txt"])
        (model.selected, model.revealed) = (nil, nil)
        model.stepSuggestion(1)
        #expect(model.selected?.path == "d.txt")
        model.bySeverity = false
        #expect(model.listed.map(\.path) == ["b.txt", "c.txt", "d.txt"])

        // A test that checks less goes before everything else, however minor it is said to be.
        model.bySeverity = true
        model.review(with: agent(folder, answer([("c.txt", 1, "no longer checks the total"), ("d.txt", 1, "big")])
            .replacingOccurrences(of: #""high","title":"no longer"#, with: #""low","loosens_test":true,"title":"no longer"#)))
        #expect(await base.until { model.suggestions(for: "c.txt").first?.comment.loosensTest == true })
        #expect(model.listed.map(\.path) == ["c.txt", "d.txt", "b.txt"])
    }

    @Test func aCheckpointsChangesAreSummarized() async throws {
        let folder = RepoModelTests.Folder()
        let a = folder.repo("a", file: "one.txt")
        let model = RepoModel()
        let fake = agent(folder, #"echo '{"title":"New files","text":"","points":[{"text":"Both","files":["b.txt","c.txt"]}]}'"#)
        model.installedAgents = [fake]
        model.open(a.path, remember: false)
        #expect(await base.until { model.repo != nil })
        let id = try #require(try model.repo?.createCheckpoint(label: "before")).id
        a.write("b.txt"); a.write("c.txt")
        model.history = .checkpoint(id)
        #expect(await base.until { model.commitFiles.count == 2 && model.comparison != nil })

        model.summarize(with: fake)
        #expect(await base.until { model.summaries[id]?.result != nil })
        let summary = try #require(model.summaries[id]?.result)
        model.commitFile = nil
        model.openNext(of: summary.points[0].files)
        #expect(model.commitFile?.path == "b.txt")
        model.openNext(of: summary.points[0].files)
        #expect(model.commitFile?.path == "c.txt")

        // A failure leaves the summary; stopping ends the agent.
        model.summarize(with: agent(folder, "exit 1"))
        #expect(await base.until { model.alert != nil })
        #expect(model.summaries[id]?.result?.title == "New files")
        model.summarize(with: agent(folder, "sleep 5"))
        let running = model.summaries[id]?.stop
        model.closeSummary(of: id)
        #expect(running?.stopped() == true && model.summaries[id] == nil)

        model.useAsCommitMessage(summary)
        #expect(model.drafts[model.path]?.summary == "New files" && model.drafts[model.path]?.details == "- Both")
        #expect(model.history == .uncommitted)
    }

    @Test func writingACommitMessageCanBeStopped() async {
        let folder = RepoModelTests.Folder()
        let a = folder.repo("a", file: "one.txt")
        a.write("b.txt"); a.git("add", "b.txt")
        let model = RepoModel()
        model.installedAgents = [agent(folder, "exit 1")]
        model.open(a.path, remember: false)
        #expect(await base.until { model.rows.count == 1 })
        model.suggestMessage(with: agent(folder, "sleep 5"))
        let first = model.writing[model.path]
        model.stopWriting()
        #expect(first?.stopped() == true && model.writing.isEmpty)
        model.suggestMessage(with: agent(folder, #"echo '{"subject":"Add b","body":""}'"#))
        #expect(await base.until { model.writing.isEmpty })
        #expect(model.drafts[model.path]?.summary == "Add b" && model.alert == nil)
    }

    @Test func theBranchsChangesFollowItsCommits() async {
        let folder = RepoModelTests.Folder()
        let a = folder.repo("a", file: "one.txt")
        a.git("switch", "-q", "-c", "work")
        a.commit("two.txt")
        let model = RepoModel()
        model.installedAgents = [agent(folder, "exit 1")] // before open: it would look for real ones, and CI has none
        model.open(a.path, remember: false)
        #expect(await base.until { model.branch == "work" })
        model.showBranchChanges()
        #expect(await base.until { model.history == .branch(base: "main") && model.commitDiff != nil })
        #expect(model.commitFiles.map(\.path) == ["two.txt"])
        a.commit("a.txt")
        model.refresh()
        #expect(await base.until { model.commitFiles.map(\.path) == ["a.txt", "two.txt"] })
        #expect(model.commitFile?.path == "two.txt", "the open file stays open")
    }

    @Test func cardsSitUnderTheirLineAndDontCutTheChange() throws {
        func line(_ kind: LineKind, _ old: UInt32?, _ new: UInt32?, _ text: String) -> DiffLine {
            DiffLine(kind: kind, oldLine: old, newLine: new, text: text, noEol: false, crlf: false, spans: [])
        }
        let lines = [line(.context, 1, 1, "a"), line(.added, nil, 2, "b"), line(.added, nil, 3, "c"), line(.context, 2, 4, "d")]
        let split = [SplitRow(left: 0, right: 0), SplitRow(left: nil, right: 1), SplitRow(left: nil, right: 2), SplitRow(left: 3, right: 3)]
        func item(_ n: UInt32, _ code: String) -> ReviewItem {
            ReviewItem(comment: ReviewComment(path: "f", line: n, removed: false, code: code, severity: .high, title: "t", body: "", suggestion: nil, original: nil))
        }
        let table = DiffTable.Coordinator()
        table.diff = FileDiff(binary: false, truncated: false, hunks: [Hunk(header: "@@", lines: lines, split: split)])
        table.suggestions = [item(2, "b"), item(9, "gone")]
        for isSplit in [false, true] {
            table.split = isSplit
            table.rebuild()
            let cards = table.items.indices.filter { if case .suggestion = table.items[$0] { true } else { false } }
            #expect(cards == [0, 4], "the one without a line on top, the other under line 2")
            #expect(table.changes == [3..<6], "one change, card included")
        }
    }

    private func thread(_ id: String, path: String?, line: UInt32? = nil, code: String? = nil, resolved: Bool = false) -> PullRequestThread {
        PullRequestThread(id: id, at: path.map { ThreadLine(path: $0, line: line, removed: false, code: code, place: .near) }, resolved: resolved, resolvedBy: nil, settles: "s\(id)", threaded: true,
                          notes: [PullRequestNote(author: "ada", body: "Why?", time: "2026-01-02T03:04:05Z", url: "https://example.com", verdict: nil)])
    }

    @Test func threadsAreUnderTheirLinesInTheBranchsChanges() async {
        let folder = RepoModelTests.Folder()
        let a = folder.repo("a", file: "one.txt")
        a.git("switch", "-q", "-c", "work")
        a.write("b.txt"); a.git("add", "."); a.git("commit", "-q", "-m", "b")
        let model = RepoModel()
        model.installedAgents = [agent(folder, "exit 1")]
        model.open(a.path, remember: false)
        #expect(await base.until { model.branch == "work" })
        let pr = PullRequest(number: 1, url: "", base: "main", branch: "work", head: "", title: "Better b", author: "ada")
        let threads = [thread("1", path: "b.txt", line: 1), thread("2", path: "b.txt", line: 1, resolved: true), thread("3", path: nil), thread("4", path: "gone.txt")]
        model.discussion = Discussion(pullRequest: pr, me: "me", threads: threads, cut: false)
        #expect(model.threads(for: "b.txt").isEmpty, "not among uncommitted changes")
        #expect(PullRequestStrip.shows(model) && model.openPullRequest?.about == "Better b · ada")
        model.history = .branch(base: "main")
        #expect(await base.until { !model.commitFiles.isEmpty })
        #expect(model.threads(for: "b.txt").map(\.id) == ["1"])
        #expect(!PullRequestStrip.shows(model), "its changes are shown already")
        #expect(model.reveal(threads[0]) && model.revealedThread == "1" && model.commitFile?.path == "b.txt")
        #expect(!model.reveal(threads[3]))
        model.open(folder.repo("other", file: "x.txt").path, remember: false)
        #expect(model.discussion == nil)
    }

    @Test func aThreadWaitsForWhoeverIsNext() {
        func turn(_ authors: [String], by author: String, gone: Bool = false, resolved: Bool = false, onLine: Bool = true) -> Turn {
            let pr = PullRequest(number: 1, url: "", base: "main", branch: "work", head: "", title: "", author: author)
            let at = ThreadLine(path: "f", line: 1, removed: false, code: nil, place: gone ? .gone : .exact)
            let notes = authors.map { PullRequestNote(author: $0, body: "x", time: "", url: "", verdict: nil) }
            let thread = PullRequestThread(id: "1", at: onLine ? at : nil, resolved: resolved, resolvedBy: nil, settles: onLine ? "1" : nil, threaded: true, notes: notes)
            return Discussion(pullRequest: pr, me: "me", threads: [thread], cut: false).turn(of: thread)
        }
        // My pull request: whatever others said last, and what I noted myself.
        #expect(turn(["ada"], by: "me") == .mine)
        #expect(turn(["ada", "me"], by: "me") == .others)
        #expect(turn(["me"], by: "me") == .mine)
        // Somebody else's, which I review: once it was answered, or the line changed.
        #expect(turn(["me"], by: "ada") == .others)
        #expect(turn(["me", "ada"], by: "ada") == .mine)
        #expect(turn(["me"], by: "ada", gone: true) == .mine)
        #expect(turn(["bob", "ada"], by: "ada") == .others, "not my conversation")
        #expect(turn(["me", "ada"], by: "ada", resolved: true) == .resolved)
        #expect(turn(["ada"], by: "me", onLine: false) == .general)
    }

    @Test func aResolvedThreadStaysInPlaceUntilTheReaderMovesOn() async {
        let folder = RepoModelTests.Folder()
        let a = folder.repo("a", file: "one.txt")
        a.git("switch", "-q", "-c", "work")
        for file in ["b.txt", "c.txt"] { a.write(file); a.git("add", "."); a.git("commit", "-q", "-m", file) }
        let model = RepoModel()
        model.installedAgents = [agent(folder, "exit 1")]
        model.open(a.path, remember: false)
        #expect(await base.until { model.branch == "work" })
        let pr = PullRequest(number: 1, url: "", base: "main", branch: "work", head: "", title: "", author: "me")
        model.discussion = Discussion(pullRequest: pr, me: "me", threads: [thread("1", path: "b.txt", line: 1), thread("2", path: "c.txt", line: 1), thread("3", path: "c.txt", line: 1, resolved: true)], cut: false)
        model.history = .branch(base: "main")
        #expect(await base.until { model.commitFiles.count == 2 })
        #expect(model.openThreads == (all: 2, mine: 2))
        #expect(await base.until { model.commitDiff != nil })
        #expect(model.stepThread(1) && model.revealedThread == "1" && !model.reading)

        model.settled("1", true)
        #expect(model.openThreads == (all: 1, mine: 1))
        #expect(model.threads(for: "b.txt").first?.resolvedBy == "me" && model.openThreads(for: "b.txt").isEmpty)
        #expect(model.turn(of: model.threads(for: "b.txt")[0]) == .mine, "it stays in its group")
        #expect(model.stepThread(1))
        #expect(await base.until { model.revealedThread == "2" && model.commitFile?.path == "c.txt" })
        model.settled("1", false)
        #expect(model.openThreads.all == 2 && model.settledHere.isEmpty)
        for id in ["1", "2"] { model.settled(id, true) }
        #expect(!model.stepThread(1), "nothing is open")
    }

    @Test func threadsAreGoneThroughAsTheyAreOnScreen() {
        func line(_ kind: LineKind, _ old: UInt32?, _ new: UInt32?, _ text: String) -> DiffLine {
            DiffLine(kind: kind, oldLine: old, newLine: new, text: text, noEol: false, crlf: false, spans: [])
        }
        // The removed line 6 is above the new line 3.
        let diff = FileDiff(binary: false, truncated: false, hunks: [Hunk(header: "@@", lines: [line(.removed, 6, nil, "old"), line(.added, nil, 3, "new")], split: [])])
        func on(_ id: String, _ n: UInt32, _ removed: Bool, _ code: String, _ place: LinePlace = .exact) -> PullRequestThread {
            var t = thread(id, path: "f", line: n)
            t.at = ThreadLine(path: "f", line: n, removed: removed, code: code, place: place)
            return t
        }
        let threads = [on("new", 3, false, "new"), on("old", 6, true, "old"), on("gone", 9, false, "x", .gone)]
        #expect(RepoModel.inOrder(threads, in: diff).map(\.id) == ["gone", "old", "new"])
    }

    @Test func anOpenPullRequestIsComparedWithItsOwnBase() async {
        let folder = RepoModelTests.Folder()
        let a = folder.repo("a", file: "one.txt")
        let remote = folder.url.appending(path: "remote.git").path
        a.git("init", "-q", "--bare", remote)
        a.git("remote", "add", "origin", remote)
        a.git("switch", "-q", "-c", "next")
        a.commit("two.txt")
        a.git("switch", "-q", "-c", "work")
        a.commit("three.txt")
        a.git("push", "-q", "origin", "main", "next", "work")
        let model = RepoModel()
        model.installedAgents = [agent(folder, "exit 1")]
        model.open(a.path, remember: false)
        #expect(await base.until { model.branch == "work" })
        #expect(!PullRequestStrip.shows(model))
        let pr = PullRequest(number: 1, url: "", base: "next", branch: "work", head: "", title: "", author: "")
        model.discussion = Discussion(pullRequest: pr, me: "me", threads: [], cut: false)
        model.showBranchChanges()
        #expect(await base.until { model.history == .branch(base: "origin/next") && !model.commitFiles.isEmpty })
        #expect(model.commitFiles.map(\.path) == ["three.txt"])
        #expect(!model.fetchingPullRequest && model.alert == nil)
    }

    @Test func aThreadsCardIsUnderItsLine() {
        let lines = (1...3).map { DiffLine(kind: .added, oldLine: nil, newLine: UInt32($0), text: "l\($0)", noEol: false, crlf: false, spans: []) }
        let table = DiffTable.Coordinator()
        table.diff = FileDiff(binary: false, truncated: false, hunks: [Hunk(header: "@@", lines: lines, split: [])])
        table.threads = [thread("by text", path: "f", line: 9, code: "l2"), thread("by number", path: "f", line: 3), thread("gone", path: "f", line: 1, code: "x")]
        table.rebuild()
        #expect(table.items.map { $0.card?.id } == [AnyHashable("gone"), nil, nil, nil, AnyHashable("by text"), nil, AnyHashable("by number")])
    }

    @Test func aCommentIsOnTheLineThatIsPointedAt() {
        let old = DiffLine(kind: .removed, oldLine: 1, newLine: nil, text: "old", noEol: false, crlf: false, spans: [])
        let new = DiffLine(kind: .added, oldLine: nil, newLine: 1, text: "new", noEol: false, crlf: false, spans: [])
        let table = DiffTable.Coordinator(), view = NSTableView(frame: NSRect(x: 0, y: 0, width: 400, height: 100))
        table.table = view
        table.diff = FileDiff(binary: false, truncated: false, hunks: [Hunk(header: "@@", lines: [old, new], split: [SplitRow(left: 0, right: 1)])])
        var on: [String] = []
        table.rebuild()
        #expect(table.commentPlace(row: 1, x: 0) == nil, "no pull request")
        table.onComment = { on.append($0.text) }
        #expect(table.commentPlace(row: 0, x: 0) == nil, "a hunk's title")
        table.commentPlace(row: 2, x: 300)?.run()
        table.split = true
        table.rebuild()
        table.commentPlace(row: 1, x: 10)?.run()
        table.commentPlace(row: 1, x: 300)?.run()
        #expect(on == ["new", "old", "new"])
    }

    @Test func aNotesCodeIsApartAndWhatTheSiteHidesIsNotShown() {
        let parts = NoteText.parts("Use this:\r\n```suggestion\r\n    let a = 1\r\n```\r\n<!-- bot:\r\nid -->\r\nThanks")
        #expect(parts == [.init(code: false, text: "Use this:"), .init(code: true, text: "    let a = 1"), .init(code: false, text: "Thanks")])
        for time in ["2026-01-02T03:04:05Z", "2026-01-02T03:04:05.123Z", "2026-01-02T06:04:05.123+03:00"] {
            let note = PullRequestNote(author: "", body: "", time: time, url: "", verdict: nil)
            #expect(note.date.map { Int($0.timeIntervalSince1970) } == 1_767_323_045, "\(time)")
        }
    }

    @Test func aBranchNameComesFromTheTitle() {
        #expect(PullRequestSheet.slug("Fix the login (again)!") == "fix-the-login-again")
        #expect(PullRequestSheet.slug("Giriş ışığı: çöz") == "giris-isigi-coz")
        #expect(PullRequestSheet.slug("  ") == "")
        #expect(PullRequestSheet.slug("Check stock against the quantity already in the warehouse") == "check-stock-against-the-quantity-already-in-the", "no half word")
        #expect(PullRequestSheet.slug(String(repeating: "a", count: 80)).count == 50)
    }

    @Test func theReviewsLanguageIsAChoice() {
        let before = UserDefaults.standard.string(forKey: ReviewLanguage.key)
        defer { UserDefaults.standard.set(before, forKey: ReviewLanguage.key) }
        UserDefaults.standard.removeObject(forKey: ReviewLanguage.key)
        #expect(ReviewLanguage.chosen.forAgent == nil)
        UserDefaults.standard.set(ReviewLanguage.turkish.rawValue, forKey: ReviewLanguage.key)
        #expect(ReviewLanguage.chosen.forAgent == "Turkish")
    }

    @Test func suggestionsAreCopiedAsMarkdown() {
        func comment(_ title: String, _ code: String?) -> ReviewComment {
            ReviewComment(path: "a.txt", line: 3, removed: false, code: "", severity: .low, title: title, body: "Why", suggestion: code, original: nil)
        }
        #expect(PullRequestSheet.markdown([comment("One", nil), comment("Two", "x\ny")]) == "**`a.txt`:3 One**\n\nWhy\n\n**`a.txt`:3 Two**\n\nWhy\n\n    x\n    y")
    }

    /// The card and the bar draw at a usable size in a narrow pane.
    @Test func cardsGrowWithTheirText() {
        func height(_ body: String, _ width: CGFloat) -> CGFloat {
            let c = ReviewComment(path: "f", line: 1, removed: false, code: "", severity: .low, title: "Title", body: body, suggestion: nil, original: nil)
            return NSHostingController(rootView: SuggestionCard(item: ReviewItem(comment: c), placed: true) { _ in }).sizeThatFits(in: CGSize(width: width, height: 10_000)).height
        }
        let long = String(repeating: "some words ", count: 40)
        #expect(height(long, 300) > height(long, 700) && height(long, 700) > height("", 700))
    }
}

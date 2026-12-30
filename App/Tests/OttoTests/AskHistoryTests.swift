import AppKit
import OttoCore
import Testing
@testable import Otto

/// Questions in the search field, with a script for an agent.
@MainActor @Suite(.serialized) struct AskHistoryTests {
    private let base = RepoModelTests()

    private func agent(_ folder: RepoModelTests.Folder, _ body: String) -> AgentKind {
        let script = folder.url.appending(path: "agent.sh")
        try! "#!/bin/sh\ncat > /dev/null\n\(body)\n".write(to: script, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return .custom(command: script.path)
    }

    @Test func aQuestionBeginsWithAQuestionMark() {
        #expect(RepoModel.question(in: " ? when was it ") == "when was it")
        #expect(RepoModel.question(in: "?") == "")
        #expect(RepoModel.question(in: "why?") == nil && RepoModel.question(in: "") == nil)
    }

    @Test func anAnswerTakesThePlaceOfTheHistoryUntilTheQuestionChanges() async {
        let folder = RepoModelTests.Folder()
        let r = folder.repo("a", file: "one.txt")
        r.commit("two.txt"); r.commit("three.txt")
        let model = RepoModel()
        let fake = agent(folder, #"echo '{"answer":"With the second.","matches":[{"commit":2,"reason":"adds two"}]}'"#)
        model.installedAgents = [fake] // before open: it would look for real ones, and CI has none
        model.open(r.path, remember: false)
        #expect(await base.until { model.log.count == 3 })

        model.query = "? when did two come"
        #expect(HistoryStrip.shows(model) && model.asked == nil && model.results == nil, "nothing is sent while typing")
        model.ask(with: fake)
        #expect(await base.until { model.results != nil })
        #expect(model.results?.map(\.summary) == ["add two.txt"] && model.asked?.result?.answer == "With the second.")
        #expect(model.reasons == [model.log[1].id: "adds two"])

        // It stays through a refresh.
        r.commit("four.txt")
        model.refresh()
        #expect(await base.until { model.log.count == 4 })
        #expect(model.results?.count == 1)

        model.query = "two"
        #expect(model.asked == nil && model.reasons.isEmpty)
        #expect(await base.until { model.results?.count == 1 }, "a search again")
        model.query = ""
        #expect(model.results == nil)
    }

    /// Every request costs, so Return again and again sends one.
    @Test func theSameQuestionIsSentOnce() async {
        let folder = RepoModelTests.Folder()
        let r = folder.repo("a", file: "one.txt")
        let sent = folder.url.appending(path: "sent")
        let fake = agent(folder, #"echo x >> '\#(sent.path)'; sleep 0.4; echo '{"answer":"Then.","matches":[{"commit":1,"reason":"it"}]}'"#)
        func count() -> Int { ((try? String(contentsOf: sent, encoding: .utf8)) ?? "").split(separator: "\n").count }
        let model = RepoModel()
        model.installedAgents = [fake]
        model.open(r.path, remember: false)
        #expect(await base.until { model.log.count == 1 })

        model.query = "? when"
        for _ in 1...3 { model.ask(with: fake) }
        #expect(await base.until { model.asked?.result != nil })
        model.asked?.closed = true
        model.ask(with: fake)
        #expect(model.asked?.closed == false && model.asked?.result != nil, "the answer is back")
        #expect(count() == 1)

        model.query = "? why"
        model.ask(with: fake)
        #expect(await base.until { model.asked?.result != nil })
        #expect(count() == 2)
    }

    /// The search from the answer brings its commits back in their order, also from another branch.
    @Test func theAnswersSearchFindsItsCommitsAgain() async throws {
        let folder = RepoModelTests.Folder()
        let r = folder.repo("a", file: "one.txt")
        r.commit("two.txt"); r.commit("three.txt")
        let fake = agent(folder, #"echo '{"answer":"Both.","matches":[{"commit":3,"reason":"a"},{"commit":1,"reason":"b"}]}'"#)
        let model = RepoModel()
        model.installedAgents = [fake]
        model.open(r.path, remember: false)
        #expect(await base.until { model.log.count == 3 })
        model.query = "? which"
        model.ask(with: fake)
        #expect(await base.until { model.asked?.result != nil })
        let answered = model.results?.map(\.id)
        let search = try #require(model.asked?.result?.search)
        #expect(answered?.count == 2)

        r.git("checkout", "-q", "--detach", "HEAD~2")
        model.query = search
        #expect(model.asked == nil && model.listsCommits)
        #expect(await base.until { model.results != nil })
        #expect(model.results?.map(\.id) == answered)
        model.query = "sha:abc"
        #expect(!model.listsCommits)
    }

    @Test func aStoppedOrFailedQuestionLeavesTheHistory() async {
        let folder = RepoModelTests.Folder()
        let r = folder.repo("a", file: "one.txt")
        let model = RepoModel()
        model.installedAgents = [agent(folder, "exit 1")]
        model.open(r.path, remember: false)
        #expect(await base.until { model.log.count == 1 })
        model.query = "? what"
        model.ask(with: agent(folder, "echo no >&2; exit 1"))
        #expect(await base.until { model.alert != nil })
        #expect(model.asked == nil && model.results == nil)

        model.ask(with: agent(folder, "sleep 5"))
        let stop = model.asked?.stop
        model.endQuestion()
        #expect(stop?.stopped() == true && model.asked == nil)
    }

    /// A row with a reason has a second line; without reasons the rows are as before.
    @Test func reasonsMakeRowsTaller() {
        #expect(LogView.Coordinator.tallRowHeight > LogView.Coordinator.rowHeight)
        let c = LogView.Coordinator()
        let table = NSTableView()
        table.addTableColumn(NSTableColumn(identifier: .init("summary")))
        c.table = table
        c.rows = [LogRow(id: "abc", summary: "add two", author: "t", time: 0, refs: [], isHead: false, col: 0, top: [], bottom: [], fold: nil)]
        func text() -> String? { (c.tableView(table, viewFor: table.tableColumns[0], row: 1) as? NSTableCellView)?.textField?.stringValue }
        #expect(text() == "add two")
        c.reasons = ["abc": "because"]
        #expect(text() == "add two\nbecause")
    }
}

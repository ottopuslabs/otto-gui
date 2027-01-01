import AppKit
import OttoCore
import Testing
@testable import Otto

/// A git operation in plain words, with a script for an agent: what the sheet lets the user do, and when.
@MainActor @Suite(.serialized) struct PlainWordsTests {
    private let base = RepoModelTests()

    /// Answers with these steps, and with `message` when it is asked for one.
    private func agent(_ folder: RepoModelTests.Folder, steps: [String], leftOut: String = "", message: String = "") -> AgentKind {
        let script = folder.url.appending(path: "agent.sh")
        let answer = #"{"summary":"It happens.","left_out":"\#(leftOut)","steps":[\#(steps.joined(separator: ","))]}"#
        try! "#!/bin/sh\nif grep -c 'Write a git commit message' > /dev/null; then\ncat <<'JSON'\n{\"subject\":\"\(message)\",\"body\":\"\"}\nJSON\nelse\ncat <<'JSON'\n\(answer)\nJSON\nfi\n".write(to: script, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return .custom(command: script.path)
    }

    private func step(_ operation: String, name: String = "", target: String = "", mode: String = "", message: String = "") -> String {
        #"{"operation":"\#(operation)","name":"\#(name)","new_name":"","target":"\#(target)","commits":[],"mode":"\#(mode)","message":"\#(message)"}"#
    }

    private func open(_ r: RepoModelTests.Repo, _ agent: AgentKind) async -> RepoModel {
        r.git("config", "user.name", "t"); r.git("config", "user.email", "t@example.com")
        let model = RepoModel()
        model.installedAgents = [agent] // before open: it would look for real ones, and CI has none
        model.open(r.path, remember: false)
        #expect(await base.until { !model.log.isEmpty })
        return model
    }

    @Test func stepsRunOnlyAfterTheUserAgreesAndUndoTogether() async throws {
        let folder = RepoModelTests.Folder()
        let r = folder.repo("a", file: "one.txt")
        r.write("two.txt")
        let fake = agent(folder, steps: [step("create_branch", name: "work", mode: "switch"), step("commit", mode: "all")])
        let model = await open(r, fake)
        let words = PlainWords()
        #expect(!words.canAsk)
        words.text = "commit it on a new branch"
        words.ask(model, with: fake)
        #expect(words.asking && !words.canAsk)
        #expect(await base.until { words.plan != nil })
        #expect(words.plan?.steps.map(\.action.title) == ["Create branch work and check it out", "Commit all changes"])
        #expect(model.branch == "main" && !words.canRun, "nobody gave the commit a message yet")
        #expect(await base.until { words.writing == nil })
        #expect(!words.canRun, "an empty one is none")
        words.write("add two", in: 1, model)
        #expect(words.canRun)
        #expect(await base.until { words.preview?.rows.first?.summary == "add two" })
        #expect(words.preview?.rows.first?.refs == ["work"] && words.preview?.coming.count == 1 && words.preview?.branch == "work" && words.preview?.changes == 0)
        #expect(model.log.first?.summary != "add two", "only shown")

        var finished = false
        words.start(model) { finished = true }
        #expect(await base.until { finished && model.branch == "work" && model.log.first?.summary == "add two" })
        #expect(words.place(1) == .done && model.undoLabel == "“commit it on a new branch”")
        model.perform { _ = try $0.undo() }
        #expect(await base.until { model.branch == "main" && model.branches.count == 1 && model.rows.map(\.path) == ["two.txt"] })
    }

    @Test func theAgentWritesTheMessageAndTheBranchCanBeRenamed() async {
        let folder = RepoModelTests.Folder()
        let r = folder.repo("a", file: "one.txt")
        r.write("two.txt")
        let fake = agent(folder, steps: [step("create_branch", name: "work", mode: "switch"), step("commit", mode: "all")], message: "Add two")
        let model = await open(r, fake)
        let words = PlainWords()
        words.text = "commit it on a new branch"
        words.ask(model, with: fake)
        #expect(await base.until { words.canRun })
        #expect(words.plan?.steps[1].action.message == "Add two")
        words.rename(0, to: "ma in", model)
        #expect(!words.canRun && words.name(0) == "ma in")
        #expect(await base.until { words.nameProblem != nil && words.badName == 0 })
        words.rename(0, to: "main", model)
        #expect(await base.until { words.nameProblem?.contains("main") == true && !words.canRun })
        words.rename(0, to: "better", model)
        #expect(await base.until { words.canRun && words.preview?.branch == "better" })
        #expect(words.nameProblem == nil && words.plan?.steps[1].action.message == "Add two")
        words.forget()
        #expect(words.plan == nil && words.preview == nil)
    }

    @Test func aPreviewMarksWhatComesAndGoes() {
        func row(_ id: String, _ summary: String) -> LogRow {
            LogRow(id: id, summary: summary, author: "", time: 0, refs: [], isHead: false, col: 0, top: [], bottom: [], fold: nil)
        }
        let (c, table) = LogViewTests.table([row("1", ""), row("2", "old")])
        (c.coming, c.leaving) = (["1"], ["2"])
        func text(_ row: Int, _ column: String) -> NSAttributedString? {
            (c.tableView(table, viewFor: table.tableColumn(withIdentifier: .init(column)) ?? NSTableColumn(identifier: .init(column)), row: row) as? NSTableCellView)?.textField?.attributedStringValue
        }
        #expect(text(1, "summary")?.string == "No message yet" && text(1, "date")?.string == "to come" && text(1, "sha")?.string == "")
        #expect(text(2, "summary")?.attribute(.strikethroughStyle, at: 0, effectiveRange: nil) != nil && text(2, "date")?.string == "goes")
        #expect(!c.tableView(table, shouldSelectRow: 1) && c.tableView(table, shouldSelectRow: 2) && c.tableView(table, shouldSelectRow: 0))
        #expect((c.tableView(table, rowViewForRow: 1) as? MonoRowView)?.tint == NSColor.Fill.green && (c.tableView(table, rowViewForRow: 0) as? MonoRowView)?.tint == nil)
    }

    @Test func escInTheHistoryClosesThePanelBeforeItDropsTheSelection() throws {
        let (c, rows) = LogViewTests.table([LogViewTests.row(1)])
        let table = FocusTable()
        table.addTableColumn(NSTableColumn(identifier: .init("summary")))
        (table.dataSource, table.delegate) = (c, c)
        (c.table, c.syncing) = (table, true)
        table.reloadData()
        table.selectRowIndexes([1], byExtendingSelection: false)
        let esc = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        var closed = 0
        table.onEscape = { closed += 1 }
        table.keyDown(with: esc)
        #expect(closed == 1 && table.selectedRowIndexes == [1])
        table.onEscape = nil
        table.keyDown(with: esc)
        #expect(closed == 1 && table.selectedRowIndexes.isEmpty)
        _ = rows
    }

    @Test func otherWordsDropTheSteps() async {
        let folder = RepoModelTests.Folder()
        let r = folder.repo("a", file: "one.txt")
        let fake = agent(folder, steps: [], leftOut: "Pushing can't be done here.")
        let model = await open(r, fake)
        let words = PlainWords()
        words.text = "push"
        words.ask(model, with: fake)
        #expect(await base.until { words.plan != nil })
        #expect(words.plan?.leftOut == "Pushing can't be done here." && !words.canRun)
        words.text = "push it"
        #expect(words.plan == nil && words.canAsk)
    }

    @Test func aStepThatFailsIsShownWhereItIs() async {
        let folder = RepoModelTests.Folder()
        let r = folder.repo("a", file: "one.txt")
        r.write("two.txt")
        let fake = agent(folder, steps: [step("create_branch", name: "work", mode: "switch"), step("commit", mode: "all", message: "x"), step("checkout", name: "main")])
        let model = await open(r, fake)
        let hook = r.path + "/.git/hooks/pre-commit"
        try! FileManager.default.createDirectory(atPath: r.path + "/.git/hooks", withIntermediateDirectories: true)
        try! "#!/bin/sh\necho not today >&2\nexit 1\n".write(toFile: hook, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)
        let words = PlainWords()
        words.text = "do it"
        words.ask(model, with: fake)
        #expect(await base.until { words.canRun })
        words.start(model) { Issue.record("it did not finish") }
        #expect(await base.until { words.run != nil })
        #expect([0, 1, 2].map(words.place) == [.done, .stopped, .waiting])
        #expect(words.problem?.contains("not today") == true && !words.canRun)
    }
}

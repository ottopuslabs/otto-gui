import Foundation
import OttoCore
import Testing
@testable import Otto

/// A git operation in plain words, with a script for an agent: what the sheet lets the user do, and when.
@MainActor @Suite(.serialized) struct PlainWordsTests {
    private let base = RepoModelTests()

    private func agent(_ folder: RepoModelTests.Folder, steps: [String], leftOut: String = "") -> AgentKind {
        let script = folder.url.appending(path: "agent.sh")
        let answer = #"{"summary":"It happens.","left_out":"\#(leftOut)","steps":[\#(steps.joined(separator: ","))]}"#
        try! "#!/bin/sh\ncat > /dev/null\ncat <<'JSON'\n\(answer)\nJSON\n".write(to: script, atomically: true, encoding: .utf8)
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
        words.write("add two", in: 1)
        #expect(words.canRun)

        var finished = false
        words.start(model) { finished = true }
        #expect(await base.until { finished && model.branch == "work" && model.log.first?.summary == "add two" })
        #expect(words.place(1) == .done && model.undoLabel == "“commit it on a new branch”")
        model.perform { _ = try $0.undo() }
        #expect(await base.until { model.branch == "main" && model.branches.count == 1 && model.rows.map(\.path) == ["two.txt"] })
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

import Foundation
import OttoCore
import Testing
@testable import Otto

@MainActor @Suite(.serialized) struct HookTests {
    private let base = RepoModelTests()

    private func hook(_ r: RepoModelTests.Repo, _ body: String) {
        let file = r.path + "/.git/hooks/pre-commit"
        try! FileManager.default.createDirectory(atPath: r.path + "/.git/hooks", withIntermediateDirectories: true)
        try! "#!/bin/sh\n\(body)\n".write(toFile: file, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file)
    }

    @Test func aHookThatStopsACommitOpensItsSheetAndIsExplained() async {
        let folder = RepoModelTests.Folder()
        let r = folder.repo("a", file: "one.txt")
        r.git("config", "user.name", "t")
        r.git("config", "user.email", "t@example.com")
        r.git("config", "commit.gpgsign", "false")
        r.write("two.txt")
        r.git("add", "two.txt")
        hook(r, "echo 'two.txt: connection timed out' >&2; exit 1")
        let model = RepoModel()
        model.installedAgents = [base.agent(folder, #"cat > /dev/null; echo '{"text":"Why.","steps":[{"text":"Do it","file":"two.txt","line":1,"command":"make fix"}]}'"#)]
        model.open(r.path, remember: false)
        #expect(await base.until { !model.rows.isEmpty })

        model.perform { try $0.commit(message: "Two", amend: false) }
        #expect(await base.until { model.hookFailure != nil })
        #expect(model.alert == nil)
        #expect(model.hookFailure?.hook == "pre-commit")
        #expect(model.hookFailure?.output == "two.txt: connection timed out") // not taken for git's own trouble
        #expect(model.hookFailure?.agent == nil) // nothing is sent before it is asked for

        // Another agent may be chosen in this Mac's settings, which then isn't there.
        guard model.aiBlocker == nil else { return }
        model.explainHook()
        #expect(await base.until { model.hookFailure?.explanation != nil })
        #expect(model.hookFailure?.explanation?.steps.first?.place == "two.txt:1")
        let stop = model.hookFailure?.stop

        // Without the hook the same commit goes through.
        model.hookFailure = nil
        #expect(stop?.stopped() == true) // closing the sheet ends the agent
        hook(r, "exit 0")
        model.perform { try $0.commit(message: "Two", amend: false) }
        #expect(await base.until { model.log.count == 2 })
        #expect(model.hookFailure == nil)
    }

    @Test func anAgentThatFailsSaysSoInTheSheetAndCanBeAskedAgain() async {
        let folder = RepoModelTests.Folder()
        let r = folder.repo("a", file: "one.txt")
        let model = RepoModel()
        model.installedAgents = [base.agent(folder, "exit 1")]
        model.open(r.path, remember: false)
        #expect(await base.until { model.log.count == 1 })
        guard model.aiBlocker == nil else { return }
        model.hookFailure = HookFailure(hook: "pre-commit", output: "no")
        model.explainHook()
        #expect(await base.until { model.hookFailure?.problem != nil })
        #expect(model.alert == nil)
        model.installedAgents = [base.agent(folder, #"cat > /dev/null; echo '{"text":"Why.","steps":[]}'"#)]
        guard model.aiBlocker == nil else { return }
        model.explainHook()
        #expect(await base.until { model.hookFailure?.explanation?.text == "Why." })
        #expect(model.hookFailure?.problem == nil)
    }

    @Test func onlyBackticksAreMarkup() {
        let text = HookFailure.withCode("Delete `log()` in [a](https://example.com)")
        #expect(String(text.characters) == "Delete log() in [a](https://example.com)")
        #expect(text.runs.filter { $0.inlinePresentationIntent == .code }.map { String(text[$0.range].characters) } == ["log()"])
        #expect(text.runs.allSatisfy { $0.link == nil })
        #expect(String(HookFailure.withCode("a ` b").characters) == "a ` b")
    }

    @Test func thePromptForAnAgentHasTheOutputAndTheSteps() {
        var failure = HookFailure(hook: "pre-commit", output: "a.ts\n  2:3 error")
        #expect(failure.prompt.contains("The pre-commit hook") && failure.prompt.hasSuffix("    a.ts\n      2:3 error"))
        failure.explanation = HookExplanation(text: "Unused.", steps: [HookStep(text: "Delete it", path: "a.ts", line: 2, command: nil),
                                                                      HookStep(text: "Or run", path: nil, line: nil, command: "npm run fix")], withheld: [])
        #expect(failure.prompt.contains("Unused.\n- Delete it (a.ts:2)\n- Or run `npm run fix`"))
    }
}

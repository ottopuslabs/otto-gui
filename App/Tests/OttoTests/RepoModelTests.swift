import AppKit
import OttoCore
import SwiftUI
import Testing
@testable import Otto

/// RepoModel on small repositories made with the git CLI. `remember: false` keeps the user's recent
/// repositories and defaults out of it. One at a time: together they keep every core busy with git, and
/// on a machine with three each took most of the 15 seconds `until` gives it.
@MainActor @Suite(.serialized) struct RepoModelTests {
    /// A temporary folder that goes away with the test.
    final class Folder {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "otto-test-\(UUID().uuidString)").resolvingSymlinksInPath()
        init() { try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: url) }

        /// A repository named `name` with one commit of `file`, on branch `branch`.
        func repo(_ name: String, file: String, branch: String = "main") -> Repo {
            let repo = Repo(path: url.appending(path: name).path)
            try! FileManager.default.createDirectory(atPath: repo.path, withIntermediateDirectories: true)
            repo.git("init", "-q", "-b", branch)
            repo.commit(file)
            return repo
        }
    }

    struct Repo {
        let path: String

        func git(_ args: String...) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"] + args
            p.currentDirectoryURL = URL(fileURLWithPath: path)
            p.environment = ProcessInfo.processInfo.environment.merging(["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]) { $1 }
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try! p.run()
            p.waitUntilExit()
            precondition(p.terminationStatus == 0, "git \(args) failed")
        }

        /// Writes `file` and commits it.
        func commit(_ file: String) {
            write(file)
            git("add", file)
            git("commit", "-q", "-m", "add \(file)")
        }

        /// `count` commits a minute apart, far faster than one by one.
        func commits(_ count: Int) {
            let script = (1...count).map { "commit refs/heads/main\ncommitter t <t@example.com> \(1_000_000_000 + $0 * 60) +0000\ndata 5\nc\(1000 + $0)\n" }
            try! (script.joined() + "done\n").write(toFile: path + "/.git/import", atomically: true, encoding: .utf8)
            git("-c", "alias.load=!git fast-import --quiet --done < .git/import", "load")
            git("reset", "-q", "--hard")
        }

        func write(_ file: String) {
            try! "\(file)\n".write(toFile: path + "/" + file, atomically: true, encoding: .utf8)
        }
    }

    /// Polls until `condition` holds; false after `seconds`.
    func until(_ seconds: Double = 15, _ condition: () -> Bool) async -> Bool {
        let end = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            if ContinuousClock.now > end { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    @Test func opensARepository() async {
        let folder = Folder()
        let a = folder.repo("a", file: "one.txt")
        a.write("new.txt")
        let model = RepoModel()
        #expect(model.open(a.path, remember: false) == nil)
        #expect(model.path == a.path)
        #expect(await until { model.log.count == 1 && model.rows.count == 1 })
        #expect(model.branch == "main")
        #expect(model.rows.first?.path == "new.txt")
        #expect(model.log.first?.summary == "add one.txt")
        #expect(model.error == nil)
    }

    /// The View menu's items and the history's menu set the scope, as the sidebar's buttons did. No await
    /// between setting and restoring: other tests on the main actor never read the shared default meanwhile.
    @Test func theViewMenuChangesTheScope() {
        let saved = UserDefaults.standard.string(forKey: "historyScope")
        defer { UserDefaults.standard.set(saved, forKey: "historyScope") }
        let model = RepoModel()
        for (scope, _) in LogScope.choices {
            model.scopeItem(scope).wrappedValue = true
            #expect(model.scope == scope)
            #expect(LogScope.choices.filter { model.scopeItem($0.scope).wrappedValue }.map(\.scope) == [scope]) // one checked
            #expect(RepoModel().scope == scope) // remembered
        }
        model.scopeItem(model.scope).wrappedValue = false // unchecking the checked one changes nothing
        #expect(model.scope == .current)
        #expect(LogScope(stored: nil) == .current) // until one is chosen, the checked-out branch
    }

    @Test func pinsAreKeptPerRepositoryAndFollowARename() throws {
        let suite = "otto-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = Folder()
        let (a, b) = (folder.repo("a", file: "one.txt"), folder.repo("b", file: "one.txt"))
        let main = BranchTreeTests.branch("main")
        func opened(_ repo: Repo) -> RepoModel {
            let model = RepoModel()
            model.pinStore = defaults
            model.open(repo.path, remember: false)
            return model
        }
        let model = opened(a)
        model.copyPin(of: main, to: "other", in: a.path) // not pinned: nothing to take along
        #expect(model.pins.isEmpty)
        model.togglePin(Pins.key(main))
        #expect(model.pins == ["heads/main"] && opened(a).pins == ["heads/main"])
        model.open(b.path, remember: false)
        #expect(model.pins.isEmpty)
        // The rename in `a` finishes with `b` open. The old name stays, for undo.
        model.copyPin(of: main, to: "trunk", in: a.path)
        #expect(model.pins.isEmpty && opened(a).pins == ["heads/main", "heads/trunk"])
        model.open(a.path, remember: false)
        model.togglePin(Pins.key(main))
        #expect(opened(a).pins == ["heads/trunk"])
    }

    /// The merge page goes from a resolved file to the next, keeps what was begun in another, and closes
    /// with the operation.
    private struct Shown: View {
        let model: RepoModel
        var body: some View { if let path = model.merging { MergePage(model: model, path: path) } }
    }

    /// A repository whose branches main and side both changed one.txt and two.txt.
    private func conflicting(_ folder: Folder) -> Repo {
        let a = folder.repo("a", file: "one.txt")
        a.commit("two.txt")
        func change(_ text: String) {
            for f in ["one.txt", "two.txt"] { try! text.write(toFile: a.path + "/" + f, atomically: true, encoding: .utf8) }
            a.git("commit", "-qam", text)
        }
        a.git("config", "user.name", "t")
        a.git("config", "user.email", "t@example.com")
        a.git("config", "commit.gpgsign", "false")
        a.git("switch", "-qc", "side")
        change("theirs\n")
        a.git("switch", "-q", "main")
        change("ours\n")
        return a
    }

    /// "Resolve All" was silent: the answers were kept, and nothing in the window showed them.
    @Test func resolvingAllWithAIShowsTheProposals() async throws {
        let folder = Folder()
        let a = conflicting(folder)
        let model = RepoModel()
        let ai = agent(folder, #"cat >/dev/null; echo '{"resolutions":[{"id":0,"resolution":"ai","explanation":"","confidence":"high"}]}'"#)
        model.installedAgents = [ai]
        model.open(a.path, remember: false)
        model.perform { try $0.merge(branch: "side") }
        #expect(await until { model.unresolved == ["one.txt", "two.txt"] && model.operation != nil })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Shown(model: model))

        model.proposeAll(with: ai)
        #expect(model.merging == "one.txt" && model.proposing == ["one.txt", "two.txt"])
        #expect(await until { model.merges["one.txt"]?.text == "ai\n" && model.proposing.isEmpty })
        #expect(model.alert == nil && model.unresolved.count == 2, "nothing is resolved before it was looked at")
        model.merging = "two.txt"
        #expect(await until { model.merges["two.txt"]?.text == "ai\n" })

        // Opened again and asked again: the same answer is written in again.
        let one = try #require(model.merges["one.txt"])
        model.merging = "one.txt"
        #expect(await until { one.view?.window != nil })
        one.reopen(0)
        #expect(one.state.left == 1)
        model.propose(["one.txt"], with: ai)
        #expect(await until { one.text == "ai\n" && one.state.left == 0 })
        #expect(model.alert == nil)

        // Nothing left to fill, or other conflicts by now: it says so.
        model.propose(["one.txt"], with: ai)
        #expect(await until { model.alert != nil })
        #expect(model.alert?.contains("already has a result") == true)
        model.alert = nil
        try "<<<<<<< HEAD\nnew\n=======\ntheirs\n>>>>>>> side\n".write(toFile: a.path + "/one.txt", atomically: true, encoding: .utf8)
        model.propose(["one.txt"], with: ai)
        #expect(await until { model.alert != nil })
        #expect(model.alert?.contains("changed on disk") == true && one.text == "ai\n")
        window.contentView = nil
    }

    @Test func theMergePageFollowsTheConflicts() async throws {
        let folder = Folder()
        let a = conflicting(folder)
        let model = RepoModel()
        model.open(a.path, remember: false)
        model.perform { try $0.merge(branch: "side") }
        #expect(await until { model.unresolved == ["one.txt", "two.txt"] && model.operation != nil })
        #expect(model.merging == nil, "conflicts alone don't take over the window")

        model.merging = "one.txt"
        let repo = try #require(model.repo)
        model.merges["two.txt"] = MergeDocument(path: "two.txt", file: try repo.conflictFile(path: "two.txt"))
        model.perform { try $0.resolveSide(path: "one.txt", side: .ours) }
        #expect(await until { model.merging == "two.txt" })
        #expect(model.mergeFiles == ["one.txt", "two.txt"] && model.unresolved == ["two.txt"])
        #expect(model.merges["two.txt"] != nil)

        model.perform { _ = try $0.undo() }
        #expect(await until { model.unresolved.count == 2 })
        model.merging = "one.txt"
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Shown(model: model))
        #expect(await until { model.merges["one.txt"]?.view?.window != nil })
        func f7(_ modifiers: NSEvent.ModifierFlags) throws {
            let key = String(UnicodeScalar(NSF7FunctionKey)!)
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers.union(.function), timestamp: 0, windowNumber: window.windowNumber,
                                                      context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 98))
            #expect(window.performKeyEquivalent(with: event))
        }
        try f7([])
        #expect(model.merging == "two.txt", "past the last conflict F7 goes on to the next file")
        #expect(await until { model.merges["two.txt"]?.view?.window != nil })
        try f7(.shift)
        #expect(model.merging == "one.txt")
        window.contentView = nil
        model.perform { try $0.resolveSide(path: "one.txt", side: .ours) }
        #expect(await until { model.unresolved == ["two.txt"] && model.merging == "two.txt" })

        model.perform { try $0.resolveSide(path: "two.txt", side: .theirs) }
        #expect(await until { model.unresolved.isEmpty })
        #expect(model.merging == "two.txt" && model.merges.isEmpty, "the page stays, to continue from")
        model.perform { _ = try $0.undo() }
        #expect(await until { model.unresolved == ["two.txt"] })
        #expect(model.mergeFiles.count == 2)
        model.perform { try $0.resolveSide(path: "two.txt", side: .theirs) }
        #expect(await until { model.unresolved.isEmpty })
        model.continueMerge()
        #expect(await until { model.merging == nil && model.operation == nil })
        #expect(model.mergeFiles.isEmpty)
    }

    /// A repository whose branch "side" adds side.txt to main, which is checked out.
    private func diverged(_ folder: Folder) -> Repo {
        let a = folder.repo("a", file: "one.txt")
        a.git("config", "user.name", "t")
        a.git("config", "user.email", "t@example.com")
        a.git("config", "commit.gpgsign", "false")
        a.git("switch", "-qc", "side")
        a.commit("side.txt")
        a.git("switch", "-q", "main")
        a.commit("two.txt")
        return a
    }

    private func opened(_ repo: Repo) async -> RepoModel {
        let model = RepoModel()
        model.open(repo.path, remember: false)
        #expect(await until { !model.branches.isEmpty && model.undoLabel == nil && model.branch == "main" })
        return model
    }

    /// Without a sign that it runs, a slow merge looks like a press that was lost (#121).
    @Test func aMergeSaysThatItRunsAndWhatCameOfIt() async {
        let folder = Folder()
        let model = await opened(diverged(folder))
        model.join(.merge, "side", "main")
        #expect(model.busy != nil)
        #expect(await until { model.busy == nil })
        #expect(model.notice == "Merge side" && model.undoLabel == "Merge side")
        #expect(FileManager.default.fileExists(atPath: model.path + "/side.txt"))

        model.join(.merge, "side", "main")
        #expect(await until { model.busy == nil })
        #expect(model.notice?.contains("side") == true && model.notice != "Merge side", "there was nothing to merge")
    }

    /// Nothing that is asked for while something else runs gets lost, and each acts on its own branch.
    @Test func aMergeWaitsForWhatRuns() async {
        let folder = Folder()
        let a = diverged(folder)
        a.git("branch", "other")
        let model = await opened(a)
        model.sync("Fetching…", done: "Fetched") { _ in Thread.sleep(forTimeInterval: 0.2) }
        model.join(.merge, "side", "other")
        model.join(.merge, "other", "main")
        #expect(await until { model.branch == "main" && model.busy == nil && model.undoLabel == "Merge other" })
        #expect(model.alert == nil)
        #expect(FileManager.default.fileExists(atPath: model.path + "/side.txt"))
    }

    @Test func aBranchInAnotherWorktreeIsPointedOutInsteadOfMerged() async {
        let folder = Folder()
        let a = diverged(folder)
        a.git("worktree", "add", "-q", folder.url.appending(path: "b").path, "side")
        let model = await opened(a)
        #expect(await until { model.worktrees.count == 2 })
        model.join(.merge, "main", "side")
        #expect(model.elsewhere?.branch.name == "side" && model.busy == nil)
        #expect(!model.asksElsewhere("main"))
    }

    @Test func aMergeThatStopsAtConflictsDoesNotSayItIsDone() async {
        let folder = Folder()
        let a = diverged(folder)
        a.git("switch", "-q", "side")
        try! "theirs\n".write(toFile: a.path + "/two.txt", atomically: true, encoding: .utf8)
        a.git("add", "two.txt")
        a.git("commit", "-qm", "theirs")
        a.git("switch", "-q", "main")
        let model = await opened(a)
        model.join(.merge, "side", "main")
        #expect(await until { model.busy == nil && model.operation != nil })
        #expect(model.notice == nil && model.alert == nil && model.unresolved == ["two.txt"])
    }

    @Test func readsWhatIsInAStashNewFilesIncluded() async throws {
        let folder = Folder()
        let a = folder.repo("a", file: "one.txt")
        try "one.txt\nmore\n".write(toFile: a.path + "/one.txt", atomically: true, encoding: .utf8)
        a.write("new.txt")
        a.git("stash", "push", "-q", "--include-untracked", "-m", "half done")
        let model = RepoModel()
        model.open(a.path, remember: false)
        #expect(await until { model.stashes.count == 1 })
        let stash = try #require(model.stashes.first)
        await model.readStashFiles(stash.id)
        let files = try #require(model.stashFiles[stash.id])
        #expect(Set(files.map(\.path)) == ["one.txt", "new.txt"])
        let counts = LineCounts(files: files)
        #expect(counts.added == 2 && counts.removed == 0)
    }

    @Test func aFolderInsideOpensTheRepository() {
        let folder = Folder()
        let a = folder.repo("a", file: "one.txt")
        try! FileManager.default.createDirectory(atPath: a.path + "/sub", withIntermediateDirectories: true)
        let model = RepoModel()
        #expect(model.open(a.path + "/sub", remember: false) == nil)
        #expect(model.path == a.path)
    }

    @Test func aFailureKeepsTheOpenRepository() async {
        let folder = Folder()
        let a = folder.repo("a", file: "one.txt")
        let model = RepoModel()
        model.open(a.path, remember: false)
        #expect(await until { model.log.count == 1 })
        let empty = folder.url.appending(path: "empty").path
        try! FileManager.default.createDirectory(atPath: empty, withIntermediateDirectories: true)
        #expect(model.open(empty, remember: false) != nil)
        #expect(model.path == a.path && model.repo != nil && model.log.count == 1)
        #expect(model.open(a.path, remember: false) == nil) // the open one again changes nothing
        #expect(model.log.count == 1)
    }

    @Test func switchingLeavesNothingOfTheFirst() async {
        let folder = Folder()
        let a = folder.repo("a", file: "only-in-a.txt", branch: "branch-a")
        a.git("tag", "tag-a")
        a.write("dirty-a.txt")
        let b = folder.repo("b", file: "only-in-b.txt", branch: "branch-b")
        let model = RepoModel()
        model.open(a.path, remember: false)
        #expect(await until { model.log.count == 1 && model.rows.count == 1 && !model.tags.isEmpty })
        let commit = model.log[0].id
        model.history = .commit(commit)
        model.query = "only"
        model.reading = true
        model.proposing = ["dirty-a.txt"]

        #expect(model.open(b.path, remember: false) == nil)
        // At once, before anything of B is read.
        #expect(model.path == b.path)
        #expect(model.history == .uncommitted && model.selected == nil && model.commitFile == nil)
        #expect(model.query == "" && model.results == nil && !model.reading && model.proposing.isEmpty)
        #expect(model.rows.isEmpty && model.log.isEmpty && model.tags.isEmpty && model.branches.isEmpty && model.branch == "")

        #expect(await until { model.log.count == 1 && model.branch == "branch-b" })
        // A change in B reaching the model proves the earlier refreshes (A's included) are done.
        b.commit("later-in-b.txt")
        model.refresh()
        #expect(await until { model.log.count == 2 })
        #expect(model.log.map(\.summary) == ["add later-in-b.txt", "add only-in-b.txt"])
        #expect(model.rows.isEmpty && model.tags.isEmpty)
        #expect(model.branches.map(\.name) == ["branch-b"])
        #expect(model.log.allSatisfy { $0.id != commit })
    }

    /// A's refresh still running when B opens must not show up in B.
    @Test func anAnswerForTheFirstIsDropped() async {
        let folder = Folder()
        let a = folder.repo("a", file: "a.txt", branch: "branch-a")
        let b = folder.repo("b", file: "b.txt", branch: "branch-b")
        let model = RepoModel()
        for _ in 0..<10 {
            model.open(a.path, remember: false)
            model.open(b.path, remember: false)
        }
        #expect(await until { model.branch == "branch-b" && model.log.count == 1 })
        b.commit("c.txt")
        model.refresh()
        #expect(await until { model.log.count == 2 })
        #expect(model.branch == "branch-b" && model.log.allSatisfy { $0.summary != "add a.txt" })
    }

    @Test func overlappingRefreshesEndWithTheNewest() async {
        let folder = Folder()
        let a = folder.repo("a", file: "0.txt")
        let model = RepoModel()
        model.open(a.path, remember: false)
        #expect(await until { model.log.count == 1 })
        // Each refresh starts before the previous one ends, on a newer state of the repository.
        for i in 1...12 {
            a.commit("\(i).txt")
            model.refresh()
            model.refresh()
        }
        #expect(await until { model.log.count == 13 })
        a.write("last.txt")
        model.refresh()
        #expect(await until { model.rows.count == 1 })
        #expect(model.log.count == 13 && model.log.first?.summary == "add 12.txt")
    }

    /// Hundreds of changes at once: the last state wins, whatever was asked for in between.
    @Test func aFloodOfRefreshesEndsWithTheNewest() async {
        let folder = Folder()
        let a = folder.repo("a", file: "0.txt")
        let model = RepoModel()
        model.open(a.path, remember: false)
        for i in 1...20 {
            a.write("new\(i).txt")
            for _ in 0..<20 { model.refreshStatus() }
            model.refresh()
            model.refreshStatus()
            if i == 10 { a.commit("1.txt") }
            await Task.yield()
        }
        #expect(await until { model.log.count == 2 && model.rows.count == 20 })
    }

    /// What is only read when a ref has moved: the history, tags and checkpoints, here changed by others.
    @Test func followsRefsChangedOutside() async {
        let folder = Folder()
        let a = folder.repo("a", file: "0.txt")
        let model = RepoModel()
        model.open(a.path, remember: false)
        #expect(await until { model.log.count == 1 })
        a.git("tag", "v1")
        #expect(await until { model.tags.map(\.name) == ["v1"] && model.log[0].refs.contains("v1") })
        a.git("switch", "-q", "-c", "other")
        #expect(await until { model.branch == "other" && model.log[0].refs.contains("other") })
        a.commit("1.txt")
        #expect(await until { model.log.count == 2 && model.log[0].isHead })
        a.git("switch", "-q", "main")
        #expect(await until { model.branch == "main" && model.log.count == 1 && model.log[0].isHead }) // Current: "other" is not shown
        a.git("branch", "-q", "-D", "other")
        #expect(await until { model.log.count == 1 && model.branches.count == 1 })
        a.git("tag", "-d", "v1")
        #expect(await until { model.tags.isEmpty && model.log[0].refs == ["main"] })
        _ = try? model.repo?.createCheckpoint(label: "mine")
        #expect(await until { model.checkpoints.map(\.label) == ["mine"] })
        // Staged elsewhere: status alone follows.
        a.write("2.txt")
        a.git("add", "2.txt")
        #expect(await until { model.rows.map(\.staged) == [true] })
    }

    @Test func pagesStayOneHistoryWhenItChanges() async {
        let folder = Folder()
        let a = folder.repo("a", file: "0.txt", branch: "start")
        a.commits(1300)
        a.git("switch", "-q", "main")
        a.git("branch", "-q", "-D", "start")
        let model = RepoModel()
        model.open(a.path, remember: false)
        #expect(await until { model.log.count == 500 && model.branch == "main" })
        model.loadMoreLog()
        #expect(await until { model.log.count == 1000 })
        // The next page is asked for before anything here knows about the new commit.
        a.git("commit", "-q", "--allow-empty", "-m", "newest")
        model.loadMoreLog()
        #expect(await until { model.log.first?.summary == "newest" })
        #expect(model.log.count >= 1000) // a reader far down stays there
        #expect(await until { model.loadMoreLog(); return model.log.count == 1301 })
        #expect(model.log == (try? RepoHandle.open(path: a.path).log(skip: 0, limit: 5000, scope: model.scope)))
    }

    /// A click on a branch shows its history and nothing else changes; search looks through what is shown.
    @Test func aBranchIsShownWithoutACheckout() async throws {
        let folder = Folder()
        let a = folder.repo("a", file: "base.txt")
        a.git("switch", "-qc", "side")
        a.commit("side.txt")
        a.git("switch", "-q", "main")
        a.commit("main.txt")
        a.git("tag", "side", "main~1") // named like the branch
        let model = RepoModel()
        // Set back at once: other tests read the default while this one waits.
        let saved = UserDefaults.standard.string(forKey: "historyScope")
        func show(_ scope: LogScope) { model.scope = scope; UserDefaults.standard.set(saved, forKey: "historyScope") }
        show(.current)
        model.open(a.path, remember: false)
        #expect(await until { model.log.count == 2 && model.branches.count == 2 && model.tags.count == 1 })
        func log() -> [String] { model.log.map(\.summary) }
        let side = try #require(model.branches.first { $0.name == "side" })

        model.view(ViewedRef(side), tip: side.id)
        #expect(await until { log() == ["add side.txt", "add base.txt"] })
        #expect(model.history == .commit(side.id) && model.branch == "main" && model.rows.isEmpty)
        model.query = "ADD"
        #expect(await until { model.results?.map(\.summary) == ["add side.txt", "add base.txt"] })
        model.query = "main.txt"
        #expect(await until { model.results?.isEmpty == true })
        #expect(model.branches.count == 2)
        model.searchesAll = true
        #expect(await until { model.results?.map(\.summary) == ["add main.txt"] })
        model.query = ""
        #expect(model.results == nil && !model.searchesAll)

        // It follows the branch; the tag of the same name is another history.
        a.git("branch", "-qf", "side", "main")
        model.refresh()
        #expect(await until { log() == ["add main.txt", "add base.txt"] && model.viewed != nil })
        model.view(ViewedRef(model.tags[0]), tip: model.tags[0].id)
        #expect(await until { log() == ["add base.txt"] })
        model.endView()
        #expect(await until { log() == ["add main.txt", "add base.txt"] })
        #expect(model.history == .uncommitted)

        // Whatever the history is set to, a search is about the checked-out branch, and follows a checkout.
        a.git("switch", "-qc", "third", "main~1")
        a.commit("third.txt")
        a.git("switch", "-q", "main")
        show(.all)
        model.query = "add"
        #expect(await until { model.log.count == 3 && model.results?.count == 2 })
        a.git("switch", "-q", "third")
        model.refresh()
        #expect(await until { model.results?.map(\.summary) == ["add third.txt", "add base.txt"] })

        // Gone with its branch.
        model.query = ""
        let main = try #require(model.branches.first { $0.name == "main" })
        model.view(ViewedRef(main), tip: main.id)
        #expect(await until { model.log.count == 2 && model.log.first?.id == main.id })
        a.git("branch", "-qD", "main")
        model.refresh()
        #expect(await until { model.viewed == nil })

        // A checkout is announced while it runs and after, and ends the view.
        let other = try #require(model.branches.first { $0.name == "side" })
        model.view(ViewedRef(other), tip: other.id)
        model.checkout(other)
        #expect(model.switching == ViewedRef(other) && model.busy?.contains("side") == true)
        #expect(await until { model.branch == "side" && model.switching == nil })
        #expect(model.viewed == nil && model.history == .uncommitted && model.notice?.contains("side") == true)
    }

    /// A branch that another worktree has checked out is not switched to: the window asks, and its remote branch does too.
    @Test func aBranchInAnotherWorktreeIsAskedAbout() async throws {
        let folder = Folder()
        let a = folder.repo("a", file: "base.txt")
        let linked = folder.url.appending(path: "login").path
        a.git("worktree", "add", "-q", "-b", "agent/login", linked)
        a.git("update-ref", "refs/remotes/origin/agent/login", "HEAD")
        a.git("branch", "free")
        let model = RepoModel()
        model.open(a.path, remember: false)
        #expect(await until { model.worktrees.count == 2 && model.branches.contains { $0.name == "free" } })
        let held = try #require(model.branches.first { $0.name == "agent/login" })
        model.checkout(held)
        #expect(model.elsewhere?.worktree.name == "login" && model.elsewhere?.worktree.prunable == false)
        #expect(model.busy == nil && model.switching == nil && model.branch == "main")
        // The other way round it is the main one.
        let other = RepoModel()
        other.open(linked, remember: false)
        #expect(await until { other.worktrees.count == 2 && !other.branches.isEmpty })
        #expect(other.branches.first { $0.name == "main" }.flatMap(other.holder)?.isMain == true)
        // A free branch is simply checked out.
        model.elsewhere = nil
        model.checkout(try #require(model.branches.first { $0.name == "free" }))
        #expect(await until { model.branch == "free" })
        #expect(model.elsewhere == nil)
    }

    /// Worktrees are brought in together, one that fails apart, and closed; what is lost is asked about first.
    @Test func worktreesAreBroughtInAndClosed() async throws {
        let folder = Folder()
        let a = folder.repo("a", file: "base.txt")
        let paths = ["one", "two", "three"].map { folder.url.appending(path: $0).path }
        for (i, path) in paths.enumerated() {
            a.git("worktree", "add", "-q", "-b", "agent/\(i + 1)", path)
            Repo(path: path).write("new\(i + 1).txt")
        }
        Repo(path: paths[0]).write("notes.txt")
        a.git("config", "user.name", "t")
        a.git("config", "user.email", "t@example.com")
        let model = RepoModel()
        model.open(a.path, remember: false)
        #expect(await until { model.worktrees.count == 4 })
        let desk = WorktreeDesk(model)
        desk.read()
        #expect(await until { desk.states.count == 3 && desk.loaded })
        let all = desk.worktrees.sorted { $0.branch ?? "" < $1.branch ?? "" } // git's order differs between systems
        #expect(all.map(\.name) == ["one", "two", "three"])
        let (one, two, three) = (all[0], all[1], all[2])
        #expect(desk.chosen(one) == ["new1.txt", "notes.txt"])
        #expect(!desk.canBringIn(all) && desk.canClose(all), "they need messages")
        for w in all { desk.drafts[w.path]?.message = "work of \(w.name)" }
        #expect(desk.canBringIn(all))

        // A file left out would be lost: nothing happens before a yes.
        desk.drafts[one.path]?.left = ["notes.txt"]
        desk.ask([one], bringIn: true)
        #expect(desk.asking?.discards == true && desk.asking?.warning?.contains("notes.txt") == true && desk.working == nil)
        desk.asking = nil
        desk.drafts[one.path]?.left = []

        // The third changed meanwhile: it stays, and is read again.
        Repo(path: three.path).write("later.txt")
        desk.ask(all, bringIn: true)
        #expect(desk.asking == nil && desk.working != nil)
        #expect(await until { desk.isClosed(one) })
        #expect(model.undoLabel != nil, "its page offers undo at once")
        #expect(await until { desk.working == nil && model.worktrees.count == 2 && desk.states[three.path]?.files.count == 2 })
        #expect(desk.isClosed(one) && desk.isClosed(two) && !desk.isClosed(three))
        #expect(desk.problems[three.path] != nil && desk.problems.count == 1)
        #expect(desk.results[one.path]?.branch == "agent/1" && desk.results[one.path]?.committed == true)
        #expect(desk.worktrees.map(\.name).sorted() == ["one", "three", "two"], "closed ones stay in the list")
        #expect(model.branches.contains { $0.name == "agent/1" } && model.branch == "main")

        // Undone, it is an open one again.
        model.perform { _ = try $0.undo() }
        #expect(await until { model.worktrees.count == 3 })
        desk.read()
        #expect(await until { desk.states.count == 2 })
        #expect(!desk.isClosed(two) && desk.chosen(two) == ["new2.txt"])
    }

    /// A commit from a search or a parent link is in the list even when it is far below what was loaded.
    @Test func aCommitFarDownIsReached() async throws {
        let folder = Folder()
        let a = folder.repo("a", file: "0.txt", branch: "start")
        a.commits(1300)
        a.git("switch", "-q", "main")
        let model = RepoModel()
        model.open(a.path, remember: false)
        #expect(await until { model.log.count == 500 && model.branch == "main" })
        let all = try RepoHandle.open(path: a.path).log(skip: 0, limit: 5000, scope: model.scope)
        model.reveal(all[1200].id)
        #expect(await until { model.log.contains { $0.id == all[1200].id } })
        #expect(model.log == Array(all.prefix(model.log.count)))
    }

    @Test func aRepositoryThatIsReadableAgainShows() async {
        let folder = Folder()
        let a = folder.repo("a", file: "0.txt")
        let model = RepoModel()
        model.open(a.path, remember: false)
        #expect(await until { model.log.count == 1 })
        let index = URL(fileURLWithPath: a.path + "/.git/index")
        let good = try! Data(contentsOf: index)
        try! Data("broken".utf8).write(to: index)
        model.refresh()
        #expect(await until { model.error != nil })
        try! good.write(to: index) // seen as a change of the index alone
        #expect(await until { model.error == nil && model.log.count == 1 })
    }

    /// Two commits whose first files look alike (same path, kind and counts): each shows its own diff.
    @Test func aCommitShowsItsOwnDiffWhenItsFirstFileLooksLikeTheLast() async {
        let folder = Folder()
        let a = folder.repo("a", file: "one.txt")
        try! "red\n".write(toFile: a.path + "/one.txt", atomically: true, encoding: .utf8)
        a.git("commit", "-qam", "red")
        try! "blue\n".write(toFile: a.path + "/one.txt", atomically: true, encoding: .utf8)
        a.git("commit", "-qam", "blue")
        let model = RepoModel()
        model.open(a.path, remember: false)
        #expect(await until { model.log.count == 3 })
        let text = { model.commitDiff?.hunks.flatMap(\.lines).filter { $0.kind == .added }.map(\.text) ?? [] }
        model.history = .commit(model.log[0].id)
        #expect(await until { text() == ["blue"] })
        model.history = .commit(model.log[1].id)
        #expect(await until { text() == ["red"] })
        #expect(model.commitFile == model.commitFiles.first && model.commitDiffFile == model.commitFile)
    }

    @Test func aCheckpointShowsWhatChangedSinceAndKeepsUp() async {
        let folder = Folder()
        let a = folder.repo("a", file: "b.txt")
        a.write("mine.txt") // before the checkpoint: not a change since
        let model = RepoModel()
        model.open(a.path, remember: false)
        #expect(await until { model.log.count == 1 })
        _ = try? model.repo?.createCheckpoint(label: "mine")
        #expect(await until { model.checkpoints.count == 1 })
        let id = model.checkpoints[0].id
        model.history = .checkpoint(id)
        #expect(await until { model.comparison?.files.isEmpty == true })
        #expect(model.commitFile == nil && model.commitDiff == nil)

        // An agent at work, seen by the watcher: files, then a commit.
        let text = { model.commitDiff?.hunks.flatMap(\.lines).filter { $0.kind == .added }.map(\.text) ?? [] }
        a.write("c.txt")
        #expect(await until { model.commitFiles.map(\.path) == ["c.txt"] && text() == ["c.txt"] })
        try! "more\n".write(toFile: a.path + "/c.txt", atomically: true, encoding: .utf8)
        a.commit("a.txt")
        #expect(await until { model.commitFiles.map(\.path) == ["a.txt", "c.txt"] && model.comparison?.commits == 1 })
        #expect(await until { model.commitFile?.path == "c.txt" && text() == ["more"] }) // the open file stays open

        // Restored: what git tracks is as it was, and undo brings the agent's work back.
        #expect(model.comparison?.untracked == ["c.txt"])
        model.perform { try $0.restoreCheckpoint(id: id, delete: []) }
        #expect(await until { model.commitFiles.map(\.path) == ["c.txt"] })
        model.perform { _ = try $0.undo() }
        #expect(await until { model.commitFiles.map(\.path) == ["a.txt", "c.txt"] })
        // Or with the new files deleted.
        model.perform { try $0.restoreCheckpoint(id: id, delete: ["c.txt"]) }
        #expect(await until { model.comparison?.files.isEmpty == true })
        model.perform { _ = try $0.undo() }
        #expect(await until { model.commitFiles.map(\.path) == ["a.txt", "c.txt"] })

        // Deleted: back to the changes. Undo brings the checkpoint back.
        let all = model.checkpoints.map(\.id)
        model.perform { try $0.deleteCheckpoints(ids: all) }
        #expect(await until { model.history == .uncommitted && model.comparison == nil })
        #expect(await until { model.checkpoints.isEmpty })
        model.perform { _ = try $0.undo() }
        #expect(await until { model.checkpoints.map(\.id) == all })
    }

    @Test func filesThatLostTestsComeFirst() async {
        let folder = Folder()
        let a = folder.repo("a", file: "b.txt")
        let write = { (name: String, text: String) in try! text.write(toFile: a.path + "/" + name, atomically: true, encoding: .utf8) }
        write("test_z.py", "def test_one():\n    assert f(1) == 1\n\ndef test_two():\n    assert g(2) == 2\n")
        a.git("add", ".")
        a.git("commit", "-q", "-m", "tests")
        write("test_z.py", "def test_two():\n    assert g(2) == 2\n")
        a.write("a.txt")
        let model = RepoModel()
        model.open(a.path, remember: false)
        #expect(await until { model.rows.map(\.path) == ["test_z.py", "a.txt"] })
        #expect(model.selected?.path == "test_z.py")
        #expect(model.lostTests.of("test_z.py").sentences.count == 1 && model.lostTests.map(\.name) == ["test_one"])
        #expect(model.lostTests.of("a.txt").isEmpty)

        // The same in the commit, and gone from the working tree.
        a.git("add", ".")
        a.git("commit", "-q", "-m", "agent")
        #expect(await until { model.rows.isEmpty && model.lostTests.isEmpty && model.log.count == 3 })
        model.history = .commit(model.log[0].id)
        #expect(await until { model.commitFiles.map(\.path) == ["test_z.py", "a.txt"] && model.commitLostTests.count == 1 })
    }

    @Test func steppingQuicklyEndsOnTheCommitTheArrowRestsOn() async {
        let folder = Folder()
        let a = folder.repo("a", file: "one.txt")
        for f in ["two.txt", "three.txt", "four.txt"] { a.commit(f) }
        let model = RepoModel()
        model.open(a.path, remember: false)
        #expect(await until { model.log.count == 4 })
        for row in model.log { model.history = .commit(row.id) } // ↓ held: each step drops the one before
        let last = model.log[3].id
        #expect(await until { model.commit?.id == last && model.commitFiles.map(\.path) == ["one.txt"] })
        #expect(model.commitDiff != nil)
    }

    @Test func draftsStayWithTheirRepository() async {
        let folder = Folder()
        let a = folder.repo("a", file: "a.txt")
        let b = folder.repo("b", file: "b.txt")
        let model = RepoModel()
        model.open(a.path, remember: false)
        model.drafts[model.path] = ("summary a", "details a")
        model.open(b.path, remember: false)
        #expect(model.drafts[model.path] == nil) // what the commit box shows for B
        model.drafts[model.path] = ("summary b", "")
        model.open(a.path, remember: false)
        #expect(model.drafts[model.path]?.summary == "summary a" && model.drafts[model.path]?.details == "details a")
        #expect(model.drafts[b.path]?.summary == "summary b")
    }

    // MARK: multi-select in Uncommitted changes

    /// A repository with a.txt, b.txt, c.txt committed, then all three changed; open and listed.
    func changed() async -> (RepoModel, Repo, Folder) {
        let folder = Folder()
        let r = folder.repo("m", file: "a.txt")
        r.commit("b.txt"); r.commit("c.txt")
        for f in ["a.txt", "b.txt", "c.txt"] { try! "changed \(f)\n".write(toFile: r.path + "/" + f, atomically: true, encoding: .utf8) }
        let model = RepoModel()
        #expect(model.open(r.path, remember: false) == nil)
        #expect(await until { model.rows.count == 3 })
        return (model, r, folder)
    }

    func pick(_ model: RepoModel, _ paths: [String], staged: Bool) -> Set<RepoModel.Pick> {
        Set(model.rows.filter { paths.contains($0.path) && $0.staged == staged }.map(RepoModel.Pick.init))
    }

    @Test func aSelectionStagesAndFollowsToTheOtherSide() async {
        let (model, _, folder) = await changed(); _ = folder
        model.select(pick(model, ["a.txt", "b.txt"], staged: false))
        #expect(model.marked.count == 2)
        model.toggleStage(model.targets(for: nil))
        #expect(await until { model.rows.filter(\.staged).count == 2 })
        #expect(model.marked == pick(model, ["a.txt", "b.txt"], staged: true))
        #expect(model.selected?.staged == true)
        #expect(model.rows.filter { !$0.staged }.map(\.path) == ["c.txt"])
    }

    @Test func aRightClickOutsideTheSelectionActsOnThatFileOnly() async {
        let (model, _, folder) = await changed(); _ = folder
        model.select(pick(model, ["a.txt", "b.txt"], staged: false))
        let c = model.rows.first { $0.path == "c.txt" }!
        #expect(model.targets(for: c) == [c])
        let a = model.rows.first { $0.path == "a.txt" }!
        #expect(Set(model.targets(for: a).map(\.path)) == ["a.txt", "b.txt"])
    }

    @Test func aMixedSelectionSwapsSidesAndDiscardsOnlyTheUnstaged() async {
        let (model, r, folder) = await changed(); _ = folder
        model.stageAll(model.rows.filter { $0.path == "a.txt" }, staged: false)
        #expect(await until { model.rows.contains { $0.path == "a.txt" && $0.staged } })
        model.select(pick(model, ["a.txt"], staged: true).union(pick(model, ["b.txt"], staged: false)))
        let rows = model.targets(for: nil)
        #expect(rows.count == 2)
        model.toggleStage(rows)
        #expect(await until { model.rows.contains { $0.path == "b.txt" && $0.staged } && model.rows.contains { $0.path == "a.txt" && !$0.staged } })
        #expect(model.marked == pick(model, ["b.txt"], staged: true).union(pick(model, ["a.txt"], staged: false)))
        // Discard: the staged b.txt stays.
        model.discard(model.targets(for: nil).filter { !$0.staged })
        #expect(await until { !model.rows.contains { $0.path == "a.txt" } })
        #expect(model.rows.contains { $0.path == "b.txt" && $0.staged })
        #expect((try? String(contentsOfFile: r.path + "/a.txt", encoding: .utf8)) == "a.txt\n")
    }

    @Test func discardingASelectionAndTheSelectionSurvivingARefresh() async {
        let (model, r, folder) = await changed(); _ = folder
        model.select(pick(model, ["a.txt", "c.txt"], staged: false))
        let shown = model.selected
        model.refresh()
        #expect(await until(2) { false } == false) // let the refresh land
        #expect(model.marked == pick(model, ["a.txt", "c.txt"], staged: false))
        #expect(model.selected == shown)
        // A file that went away drops out of the selection.
        model.discard(model.targets(for: nil).filter { $0.path == "c.txt" })
        #expect(await until { model.rows.count == 2 })
        #expect(model.marked == pick(model, ["a.txt"], staged: false))
        #expect(model.selected?.path == "a.txt")
        _ = r
    }

    /// An agent script that prints `body`, or fails when `body` starts with `exit`.
    func agent(_ folder: Folder, _ body: String) -> AgentKind {
        let file = folder.url.appending(path: "agent-\(UUID().uuidString).sh")
        try! "#!/bin/sh\n\(body)\n".write(to: file, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return .custom(command: file.path)
    }

    @Test func aSuggestedMessageFillsTheDraft() async {
        let folder = Folder()
        let a = folder.repo("a", file: "one.txt")
        a.write("two.txt")
        a.git("add", "two.txt")
        let model = RepoModel()
        model.installedAgents = [agent(folder, #"cat >/dev/null; echo '{"subject":"Add two","body":"Because."}'"#)] // before open: it would look for real ones
        model.open(a.path, remember: false)
        #expect(await until { model.rows.contains { $0.staged } })
        model.suggestMessage()
        #expect(Array(model.writing.keys) == [a.path])
        #expect(await until { model.writing.isEmpty })
        #expect(model.drafts[a.path]?.summary == "Add two" && model.drafts[a.path]?.details == "Because.")
        #expect(model.suggested == 1) // the commit box shows it
        #expect(model.alert == nil)
    }

    /// Typing writes the draft on every keystroke: nothing that draws from the model may hear of it.
    @Test func typingADraftRedrawsNothing() {
        let model = RepoModel()
        var changed = false
        withObservationTracking { _ = model.drafts; _ = model.suggested } onChange: { changed = true }
        model.drafts["/repo"] = ("Fix the", "")
        #expect(!changed)
    }

    @Test func aSuggestionThatFailsSaysSo() async {
        let folder = Folder()
        let a = folder.repo("a", file: "one.txt")
        a.write("two.txt")
        a.git("add", "two.txt")
        let model = RepoModel()
        model.installedAgents = [agent(folder, "cat >/dev/null; echo 'not signed in' >&2; exit 3")]
        model.open(a.path, remember: false)
        #expect(await until { model.rows.contains { $0.staged } })
        model.aiEnabled = false
        model.suggestMessage()
        #expect(model.alert?.contains("AI is off") == true && model.writing.isEmpty)
        model.alert = nil
        model.aiEnabled = true
        model.suggestMessage()
        #expect(await until { model.alert != nil })
        #expect(model.alert?.contains("not signed in") == true && model.writing.isEmpty && model.drafts[a.path] == nil)
        model.alert = nil
        try! "two.txt\n".write(toFile: a.path + "/.ottoignore", atomically: true, encoding: .utf8)
        a.git("add", ".ottoignore")
        model.suggestMessage()
        #expect(await until { model.alert != nil })
        #expect(model.alert?.contains("two.txt") == true && model.alert?.contains("signed") == false)
    }

    @Test func cherryPickAsksOnlyAboutOtherPeoplesCommits() async throws {
        let folder = Folder()
        let r = folder.repo("pick", file: "a")
        r.git("config", "user.name", "t")
        r.git("config", "user.email", "t@example.com")
        r.git("config", "commit.gpgsign", "false")
        r.git("switch", "-q", "-c", "side")
        r.commit("mine")
        r.write("theirs")
        r.git("add", "theirs")
        r.git("commit", "-q", "--author", "Ada <ada@example.com>", "-m", "add theirs")
        let model = RepoModel()
        model.open(r.path, remember: false)
        #expect(await until { model.log.count == 3 })
        let ids = model.log.map(\.id) // theirs, mine, base
        r.git("switch", "-q", "main")

        model.cherryPick([ids[1]])
        #expect(await until { FileManager.default.fileExists(atPath: r.path + "/mine") })
        #expect(model.foreignPick == nil)

        model.cherryPick([ids[0]])
        #expect(await until { model.foreignPick != nil })
        #expect(model.foreignPick?.commits.map(\.author) == ["Ada"])
        #expect(!FileManager.default.fileExists(atPath: r.path + "/theirs"))
    }
}

import Foundation
import OttoCore
import Testing
@testable import Otto

/// RepoModel on small repositories made with the git CLI. `remember: false` keeps the user's recent
/// repositories and defaults out of it.
@MainActor struct RepoModelTests {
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
}

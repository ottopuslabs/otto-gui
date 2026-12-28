import Foundation
import OttoCore
import Testing
@testable import Otto

@MainActor @Suite(.serialized) struct PushTests {
    private let base = RepoModelTests()

    private func outgoing(total: UInt32, missing: UInt32 = 0, there: String? = "b") -> Outgoing {
        Outgoing(branch: "main", head: "a", remote: "origin", target: "main", remoteHead: there, commits: [], total: total,
                 missing: [], missingTotal: missing, base: "b")
    }

    @Test func pushesOnlyWhatGitWouldTake() {
        #expect(outgoing(total: 2).canPush(force: false))
        #expect(!outgoing(total: 0).canPush(force: false))
        #expect(!outgoing(total: 0).canPush(force: true))
        #expect(outgoing(total: 0, there: nil).canPush(force: false)) // makes the branch
        #expect(!outgoing(total: 2, missing: 1).canPush(force: false))
        #expect(outgoing(total: 2, missing: 1).canPush(force: true))
        #expect(outgoing(total: 0, missing: 1).canPush(force: true)) // takes commits back
    }

    @Test func nothingGoesBeforeItIsConfirmed() async throws {
        let folder = RepoModelTests.Folder()
        let r = folder.repo("a", file: "one.txt")
        r.git("init", "-q", "--bare", "../origin.git")
        r.git("remote", "add", "origin", "../origin.git")
        let model = RepoModel()
        model.open(r.path, remember: false)
        #expect(await base.until { model.branches.count == 1 })
        let repo = try #require(model.repo)

        model.askToPush()
        #expect(model.pushing?.force == false && model.busy == nil)
        model.pushing = nil
        model.pushConfirmed() // closed with Cancel
        #expect(model.busy == nil)
        #expect(try repo.outgoing().remoteHead == nil)

        model.confirmedPush = (try repo.outgoing(), false)
        model.pushConfirmed()
        #expect(model.confirmedPush == nil && model.busy != nil)
        #expect(await base.until { model.busy == nil && model.branches.contains { $0.remote } })
        #expect(model.alert == nil)
        #expect(try repo.outgoing().total == 0)
    }
}

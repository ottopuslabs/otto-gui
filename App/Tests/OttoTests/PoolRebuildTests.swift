import Foundation
import OttoCore
import Testing
@testable import Otto

/// Inside `RepoModelTests`, so that these take turns with the others that keep git busy.
extension RepoModelTests {
    @MainActor @Suite struct PoolRebuildTests {
        private func until(_ what: String, _ done: () -> Bool) async throws {
            for _ in 0..<600 {
                if done() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            try #require(done(), "\(what)")
        }

        /// `pool` has a released branch, an open one and a commit of its own; v1 is main.
        private func model(in folder: Folder) -> RepoModel {
            let a = folder.repo("a", file: "base")
            for (key, value) in [("user.name", "t"), ("user.email", "t@example.com"), ("commit.gpgsign", "false")] { a.git("config", key, value) }
            a.git("branch", "pool")
            for name in ["shipped", "open"] {
                a.git("switch", "-q", "-c", "feature/\(name)", "main")
                a.commit(name)
                a.git("switch", "-q", "pool")
                a.git("merge", "-q", "--no-ff", "--no-edit", "feature/\(name)")
            }
            a.commit("env")
            a.git("switch", "-q", "main")
            a.git("merge", "-q", "--no-ff", "--no-edit", "feature/shipped")
            a.git("tag", "v1")
            let model = RepoModel()
            #expect(model.open(a.path, remember: false) == nil)
            return model
        }

        private func rebuild(_ model: RepoModel) -> PoolRebuild {
            PoolRebuild(model: model, pool: AppEnvironment(app: "", name: "Pool", source: .branch(name: "refs/heads/pool")), bases: ["refs/tags/v1", "refs/heads/main"])
        }

        @Test func buildsChecksAndReplaces() async throws {
            let folder = Folder()
            let model = model(in: folder), rebuild = rebuild(model)
            try await until("read") { rebuild.plan != nil }
            #expect(rebuild.plan?.items.map(\.name) == ["feature/shipped", "feature/open", "add env"])
            #expect(rebuild.carried == [false, true, nil])
            rebuild.start()
            #expect(rebuild.stage == .choosing, "one is left to decide")
            rebuild.carried[2] = false
            rebuild.start()
            try await until("built") { rebuild.stage == .checking }
            #expect(rebuild.steps.map(\.progress) == [.done])
            #expect(rebuild.files.map(\.path) == ["env"])
            rebuild.replace()
            try await until("replaced") { rebuild.stage == .replaced }
            #expect(rebuild.replaced?.branch == "pool" && rebuild.replaced?.backup.hasPrefix("backup/pool-") == true)
            let repo = try #require(model.repo)
            try await until("the build is gone") { !FileManager.default.fileExists(atPath: folder.url.path + "/a.worktrees/rebuild-pool") && (try? repo.worktrees().count) == 1 }

            // ⌥⌘Z: the page doesn't go on as if there were a new pool.
            model.perform { _ = try $0.undo() }
            try await until("undone") { (try? repo.branches().contains { $0.name.hasPrefix("backup/") }) == false }
            rebuild.noticeUndo()
            try await until("back at the choice") { rebuild.stage == .choosing }
            #expect(rebuild.replaced == nil && rebuild.carried == [false, true, false])
        }

        @Test func goingBackLeavesNothing() async throws {
            let folder = Folder()
            let model = model(in: folder), rebuild = rebuild(model)
            try await until("read") { rebuild.plan != nil }
            rebuild.carried[2] = true
            rebuild.start()
            try await until("built") { rebuild.stage == .checking }
            #expect(rebuild.files.isEmpty, "everything open came along")
            rebuild.back()
            #expect(rebuild.stage == .choosing && rebuild.carried == [false, true, true], "the choice is kept")
            let repo = try #require(model.repo)
            try await until("the build is gone") { !FileManager.default.fileExists(atPath: folder.url.path + "/a.worktrees/rebuild-pool") && (try? repo.worktrees().count) == 1 }
        }
    }
}

import Foundation
import OttoCore
import Testing
@testable import Otto

/// Inside `RepoModelTests`, so that these wait their turn too: they build a branch with git, and next to
/// the others they made one of them run out of time on a machine with three cores.
extension RepoModelTests {
    @MainActor @Suite struct PoolRebuildTests {
        private let dir = FileManager.default.temporaryDirectory.appending(path: "otto-pool-\(UUID().uuidString)")

        private func git(_ args: String...) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", dir.path, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"] + args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            try #require(p.terminationStatus == 0, "git \(args)")
        }

        private func commit(_ file: String, _ text: String) throws {
            try text.write(to: dir.appending(path: file), atomically: true, encoding: .utf8)
            try git("add", "."); try git("commit", "-q", "-m", file)
        }

        private func until(_ what: String, _ done: () -> Bool) async throws {
            for _ in 0..<600 where !done() { try await Task.sleep(for: .milliseconds(50)) }
            try #require(done(), "\(what)")
        }

        /// `pool` has a released branch, an open one and a commit of its own; v1 is main.
        private func model() throws -> RepoModel {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try git("init", "-q", "-b", "main"); try git("config", "user.name", "t"); try git("config", "user.email", "t@t")
            try commit("base", "base\n"); try git("branch", "pool")
            for name in ["shipped", "open"] {
                try git("switch", "-q", "-c", "feature/\(name)", "main"); try commit(name, name)
                try git("switch", "-q", "pool"); try git("merge", "-q", "--no-ff", "--no-edit", "feature/\(name)")
            }
            try commit("env", "test"); try git("switch", "-q", "main")
            try git("merge", "-q", "--no-ff", "--no-edit", "feature/shipped"); try git("tag", "v1")
            let model = RepoModel()
            #expect(model.open(dir.path, remember: false) == nil)
            return model
        }

        private func rebuild(_ model: RepoModel) -> PoolRebuild {
            PoolRebuild(model: model, pool: AppEnvironment(app: "", name: "Pool", source: .branch(name: "refs/heads/pool")), bases: ["refs/tags/v1", "refs/heads/main"])
        }

        @Test func buildsChecksAndReplaces() async throws {
            defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(atPath: dir.path + ".worktrees") }
            let model = try model(), rebuild = rebuild(model)
            try await until("read") { rebuild.plan != nil }
            #expect(rebuild.plan?.items.map(\.name) == ["feature/shipped", "feature/open", "env"])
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
            try await until("the build is gone") { !FileManager.default.fileExists(atPath: dir.path + ".worktrees/rebuild-pool") && (try? repo.worktrees().count) == 1 }
        }

        @Test func goingBackLeavesNothing() async throws {
            defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(atPath: dir.path + ".worktrees") }
            let model = try model(), rebuild = rebuild(model)
            try await until("read") { rebuild.plan != nil }
            rebuild.carried[2] = true
            rebuild.start()
            try await until("built") { rebuild.stage == .checking }
            #expect(rebuild.files.isEmpty, "everything open came along")
            rebuild.back()
            #expect(rebuild.stage == .choosing && rebuild.carried == [false, true, true], "the choice is kept")
            let repo = try #require(model.repo)
            try await until("the build is gone") { !FileManager.default.fileExists(atPath: dir.path + ".worktrees/rebuild-pool") && (try? repo.worktrees().count) == 1 }
        }
    }
}

import Foundation
import OttoCore
import Testing
@testable import Otto

struct PlacesTests {
    private func cell(_ presence: Presence, release: String? = nil) -> EnvironmentCell {
        EnvironmentCell(presence: presence, reason: nil, commit: nil, time: nil, by: nil, missing: 0, release: release,
                        revertedBy: nil, revertedAt: nil, compared: true)
    }

    private func branch(_ name: String, _ cells: [EnvironmentCell], deleted: Bool = false) -> PlacedBranch {
        PlacedBranch(name: name, fullName: deleted ? nil : "refs/heads/\(name)", id: name, time: 0, author: "Ada", empty: false, cells: cells)
    }

    /// A pool, release candidates and releases.
    private var places: BranchPlaces {
        func column(_ name: String, _ source: EnvironmentSource, _ at: String) -> EnvironmentColumn {
            EnvironmentColumn(environment: AppEnvironment(app: "", name: name, source: source), at: at, id: "0", time: 0, releases: [])
        }
        return BranchPlaces(
            columns: [column("Pool", .branch(name: "refs/heads/pool"), "pool"), column("RC", .tags(pattern: "v*-rc*"), "v2-rc.1"), column("Production", .tags(pattern: "v*"), "v2")],
            branches: [
                branch("released", [cell(.in), cell(.in), cell(.in, release: "v2")]),
                branch("older", [cell(.in), cell(.in), cell(.in, release: "v1")]),
                branch("candidate", [cell(.in), cell(.in), cell(.out)]),
                branch("half", [cell(.in), cell(.partly), cell(.partly, release: "v2")]),
                branch("squashed", [cell(.probably), cell(.out), cell(.probably, release: "v2")]),
                branch("taken-out", [cell(.reverted), cell(.out), cell(.out)]),
                branch("gone", [cell(.in), cell(.out), cell(.out)], deleted: true),
            ],
            moreDeleted: 0)
    }

    private func names(_ filter: PlacesFilter, query: String = "", deleted: Bool = false) -> [String] {
        places.listed(filter, query: query, deleted: deleted).map(\.name)
    }

    @Test func filters() {
        #expect(names(.all).count == 6)
        #expect(names(.all, deleted: true).count == 7)
        #expect(names(.waiting) == ["candidate", "half"])
        #expect(names(.waiting, deleted: true) == ["candidate", "half", "gone"])
        #expect(names(.here(2)) == ["released", "older", "half", "squashed"])
        #expect(names(.missing(2)) == ["candidate", "taken-out"])
        #expect(names(.new(2)) == ["released", "half", "squashed"])
        #expect(names(.all, query: " HALF ") == ["half"])
        #expect(names(.all, query: "ada").count == 6)
        // An environment that was removed meanwhile.
        #expect(names(.here(9)).isEmpty)
        #expect(places.canWait)
    }

    @Test func aPoolIsOutdatedOnceItsWorkIsReleased() {
        func there(_ commit: String?, release: String? = nil) -> EnvironmentCell {
            var c = cell(.in, release: release)
            c.commit = commit
            return c
        }
        func places(_ branches: [PlacedBranch], at release: String = "v2") -> BranchPlaces {
            func column(_ name: String, _ source: EnvironmentSource, _ at: String, _ releases: [String]) -> EnvironmentColumn {
                EnvironmentColumn(environment: AppEnvironment(app: "", name: name, source: source), at: at, id: "0", time: 0, releases: releases)
            }
            return BranchPlaces(columns: [column("Pool", .branch(name: "refs/heads/pool"), "pool", []), column("Production", .tags(pattern: "v*"), release, ["v2", "v1"])],
                                branches: branches, moreDeleted: 0)
        }
        let shipped = branch("shipped", [there("pool-merge"), there("main-merge", release: "v2")])
        let open = branch("open", [there("other-merge"), cell(.out)])
        #expect(places([shipped, open]).outdatedPool?.branches == 1)
        #expect(places([shipped, open]).outdatedPool?.release == "v2")
        #expect(places([open]).outdatedPool == nil)
        // Rebuilt: it came with the release. Or long released, or an older release is looked at.
        #expect(places([branch("shipped", [there("main-merge"), there("main-merge", release: "v2")])]).outdatedPool == nil)
        #expect(places([branch("older", [there("pool-merge"), there("main-merge", release: "v1")])]).outdatedPool == nil)
        #expect(places([branch("older", [there("pool-merge"), there("main-merge", release: "v1")])], at: "v1").outdatedPool == nil)
    }
}

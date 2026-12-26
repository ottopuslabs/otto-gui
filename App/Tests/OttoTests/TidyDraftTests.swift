import Foundation
import OttoCore
import Testing
@testable import Otto

/// What the user does to a proposal for a run of commits before it is carried out.
@MainActor struct TidyDraftTests {
    /// Commits "1", "2", … with the first `pushed` on a remote, joined as in `groups`.
    static func draft(_ groups: [(String, [Int])], pushed: Int = 0) -> TidyDraft {
        let commits = groups.flatMap(\.1).map { TidyCommit(id: "\($0)", message: "m\($0)\n\nwhy", author: "a", pushed: $0 <= pushed) }
        return TidyDraft(TidyPlan(head: "h", commits: commits, groups: groups.map { g in TidyGroup(message: g.0, commits: g.1.map { "\($0)" }) },
                                  sharedBranch: nil, withheld: []))
    }

    @Test func splitsAndJoins() {
        var d = Self.draft([("all", [1, 2, 3])])
        #expect(d.isReady)
        d.split(before: "3")
        d.split(before: "1") // nothing before it
        #expect(d.edited.groups == [TidyGroup(message: "all", commits: ["1", "2"]), TidyGroup(message: "m3\n\nwhy", commits: ["3"])])
        d.split(before: "2")
        #expect(d.groups.map(\.isChanged) == [true, false, false])
        d.joinUp(d.groups[2].id)
        d.joinUp(d.groups[0].id)
        #expect(d.edited.groups.map(\.commits) == [["1"], ["2", "3"]] && d.groups[1].summary == "m2")
    }

    @Test func needsAChangeAndMessages() {
        var d = Self.draft([("m1\n\nwhy", [1]), ("m2\n\nwhy", [2])])
        #expect(!d.isReady)
        d.write(d.groups[1].id, summary: "better", details: "")
        #expect(d.isReady && d.edited.groups[1].message == "better")
        d.write(d.groups[1].id, summary: " ")
        #expect(!d.isReady)
    }

    /// Only what is written again counts, and that is everything after the first change.
    @Test func knowsWhenPushedCommitsAreReplaced() {
        #expect(!Self.draft([("m1\n\nwhy", [1]), ("both", [2, 3])], pushed: 1).rewritesPushed)
        #expect(Self.draft([("m1\n\nwhy", [1]), ("both", [2, 3])], pushed: 2).rewritesPushed)
        #expect(Self.draft([("new", [1]), ("m2\n\nwhy", [2])], pushed: 1).rewritesPushed)
        #expect(!Self.draft([("m1\n\nwhy", [1])], pushed: 1).rewritesPushed)
    }
}

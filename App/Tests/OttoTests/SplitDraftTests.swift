import Foundation
import OttoCore
import Testing
@testable import Otto

/// What the user does to an agent's proposal before it is carried out.
@MainActor struct SplitDraftTests {
    static func draft(_ commits: [[UInt32]], pieces: UInt32 = 5) -> SplitDraft {
        let all = (1...pieces).map { id in
            SplitPiece(id: id, path: "f\(id)", oldPath: nil, kind: .modified, added: 1, removed: 0, partial: false,
                       diff: FileDiff(binary: false, truncated: false, hunks: [DiffStepsTests.hunk([.context, .added])]))
        }
        return SplitDraft(SplitPlan(base: "b", tree: "t", pieces: all,
                                    commits: commits.enumerated().map { SplitCommit(message: "c\($0.offset)\n\nwhy", pieces: $0.element) }, withheld: []))
    }

    @Test func movesPiecesAndKeepsTheirOrder() {
        var d = Self.draft([[1, 4], [2, 3, 5]])
        #expect(d.left.isEmpty && d.isReady)
        #expect(d.commits[0].summary == "c0" && d.commits[0].details == "why")
        d.move([3, 5], to: d.commits[0].id)
        #expect(d.edited.commits.map(\.pieces) == [[1, 3, 4, 5], [2]])
        d.move([1], to: nil)
        #expect(d.left == [1])
        d.move([2], to: nil)
        #expect(d.commits.count == 2 && !d.isReady) // empty, but its message isn't lost
        d.drop(d.commits[1].id)
        #expect(d.isReady && d.left == [1, 2])
        #expect(d.edited.commits == [SplitCommit(message: "c0\n\nwhy", pieces: [3, 4, 5])])
    }

    @Test func aNewCommitNeedsAMessage() {
        var d = Self.draft([[1, 2, 3, 4, 5]])
        let new = d.moveToNew([2, 5])
        #expect(d.commits.map(\.pieces) == [[1, 3, 4], [2, 5]] && !d.isReady)
        d.write(new, summary: " fix ")
        #expect(d.isReady && d.edited.commits[1].message == "fix")
    }

    @Test func reordersAndMerges() {
        var d = Self.draft([[1], [2], [3, 4, 5]])
        d.shift(d.commits[2].id, by: -1)
        #expect(d.edited.commits.map(\.pieces) == [[1], [3, 4, 5], [2]])
        d.shift(d.commits[0].id, by: -1)
        #expect(d.edited.commits.map(\.pieces) == [[1], [3, 4, 5], [2]])
        d.mergeUp(d.commits[2].id)
        #expect(d.edited.commits.map(\.pieces) == [[1], [2, 3, 4, 5]] && d.commits[1].summary == "c2")
        d.mergeUp(d.commits[0].id)
        #expect(d.commits.count == 2)
    }

    @Test func saysWhereAPartIs() {
        #expect(SplitSheet.place(Self.draft([[1]]).plan.pieces[0]) == ":1")
    }
}

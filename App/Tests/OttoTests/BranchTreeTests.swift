import Foundation
import OttoCore
import Testing
@testable import Otto

/// The sidebar's rows, worked out from names, a filter and the closed folders.
struct BranchTreeTests {
    static func branch(_ name: String, remote: String? = nil, head: Bool = false) -> BranchRow {
        BranchRow(name: name, remote: remote != nil, remoteName: remote, isHead: head, id: name, upstream: nil, ahead: 0, behind: 0, gone: false)
    }

    static func tree(_ local: [String], remote: [BranchRow] = [], tags: [String] = [], filters: [String] = [], closed: Set<String> = [],
                     head: String? = nil) -> BranchTree {
        BranchTree(.init(branches: local.map { branch($0, head: $0 == head) } + remote, tags: tags.map { TagRow(name: $0, id: $0) },
                         filters: filters, closed: closed))
    }

    /// One line per row: indented, "▾" for an open folder, "▸" and the count for a closed one, "*" where the checked-out branch is.
    static func lines<Ref>(_ rows: [RefRow<Ref>]) -> [String] {
        rows.map { row in
            String(repeating: "  ", count: row.depth) + (row.ref != nil ? "" : row.open ? "▾ " : "▸\(row.count) ") + row.label + (row.hasHead ? "*" : "")
        }
    }

    @Test func foldersNest() {
        let rows = Self.tree(["develop", "feature/login", "feature/search", "feature/ui/menu", "main"]).local
        #expect(Self.lines(rows) == ["develop", "▾ feature", "  login", "  search", "  ▾ ui", "    menu", "main"])
        #expect(rows.compactMap(\.ref?.name) == ["develop", "feature/login", "feature/search", "feature/ui/menu", "main"])
    }

    @Test func aSingleBranchHasItsFolder() {
        #expect(Self.lines(Self.tree(["release/0.2.0"]).local) == ["▾ release", "  0.2.0"])
        #expect(Self.tree([]).local.isEmpty)
    }

    /// Git has no `feature` next to `feature/x` in one place, but leftovers of a remote can look like it.
    @Test func aBranchNamedLikeAFolderIsARowOfItsOwn() {
        let remote = ["origin/feature", "origin/feature/x"].map { Self.branch($0, remote: "origin") }
        for rows in [Self.tree(["feature", "feature/x"]).local, Self.tree([], remote: remote).remote] {
            #expect(Self.lines(rows).suffix(3).map { $0.trimmingCharacters(in: .whitespaces) } == ["feature", "▾ feature", "x"])
            #expect(Set(rows.map(\.id)).count == rows.count)
        }
    }

    /// Git sorts by bytes, so "feature-a" comes before "feature/x", and capitals first. A folder stays where its first branch was.
    @Test func keepsGitsOrder() {
        #expect(Self.lines(Self.tree(["Zoo", "feature-a", "feature/x", "feature0", "main"]).local) == ["Zoo", "feature-a", "▾ feature", "  x", "feature0", "main"])
        // Tags come by version: a folder's are together all the same.
        #expect(Self.lines(Self.tree([], tags: ["v2", "app/2", "v1", "app/1"]).tags) == ["v2", "▾ app", "  2", "  1", "v1"])
    }

    @Test func remotesAreFolders() {
        let remote = [("my-fork/main", "my-fork"), ("my/team/feature/x", "my/team"), ("my/team/main", "my/team")].map { Self.branch($0.0, remote: $0.1) }
        #expect(Self.lines(Self.tree([], remote: remote).remote) == ["▾ my-fork", "  main", "▾ my/team", "  ▾ feature", "    x", "  main"])
    }

    @Test func aRemoteThatIsGoneKeepsItsBranches() {
        var left = Self.branch("old/main", remote: "old")
        left.remoteName = nil
        #expect(Self.lines(Self.tree([], remote: [left]).remote) == ["▾ old", "  main"])
    }

    @Test func aClosedFolderCountsAndShowsTheHead() {
        let names = ["bugfix/a", "feature/login", "feature/ui/menu", "feature/ui/sidebar", "main"]
        #expect(Self.lines(Self.tree(names, closed: ["heads//feature//", "heads//bugfix//"], head: "feature/ui/menu").local) == ["▸1 bugfix", "▸3 feature*", "main"])
        #expect(Self.lines(Self.tree(names, closed: ["heads//feature//ui//"], head: "feature/ui/menu").local)
            == ["▾ bugfix", "  a", "▾ feature*", "  login", "  ▸2 ui*", "main"])
    }

    /// The same folder name under a remote, or in the tags, opens and closes by itself.
    @Test func foldersOfDifferentPlacesAreDifferent() {
        let tree = Self.tree(["origin/x"], remote: [Self.branch("origin/x", remote: "origin")], tags: ["origin/x"], closed: ["heads//origin//"])
        #expect(Self.lines(tree.local) == ["▸1 origin"])
        #expect(Self.lines(tree.remote) == ["▾ origin", "  x"])
        #expect(Self.lines(tree.tags) == ["▾ origin", "  x"])
    }

    @Test func checkoutOpensEveryFolderAround() {
        #expect(BranchTree.folders(of: "main").isEmpty)
        let around = BranchTree.folders(of: "feature/ui/menu")
        #expect(around == ["heads//feature//", "heads//feature//ui//"])
        #expect(Self.tree(["feature/ui/menu"], closed: Set(around)).local.first?.id == around[0])
        #expect(Self.tree(["feature/ui/menu"], closed: [around[1]]).local.last?.id == around[1])
    }

    @Test func filtersByTheFullNameInAnyCase() {
        let names = ["feature/login", "feature/ui/Menu", "main"]
        let remote = ["origin/feature/ui/menu", "origin/main"].map { Self.branch($0, remote: "origin") }
        let tree = Self.tree(names, remote: remote, tags: ["v1", "ui/1"], filters: ["", "UI/"])
        #expect(Self.lines(tree.local) == ["▾ feature", "  ▾ ui", "    Menu"])
        #expect(Self.lines(tree.remote) == ["▾ origin", "  ▾ feature", "    ▾ ui", "      menu"])
        #expect(Self.lines(tree.tags) == ["▾ ui", "  1"])
        #expect(Self.lines(Self.tree(names, filters: ["menu"], closed: ["heads//feature//"]).local) == ["▸1 feature"]) // counts what matches
        #expect(Self.lines(Self.tree(names, filters: ["feature", "log"]).local) == ["▾ feature", "  login"]) // both apply
        #expect(Self.tree(names, filters: ["zzz"]).local.isEmpty)
    }

    @Test func oddNames() {
        #expect(Self.lines(Self.tree(["a/b.c", "özellik/giriş", "🐙/🦑/arm", "日本/東京"]).local)
            == ["▾ a", "  b.c", "▾ özellik", "  giriş", "▾ 🐙", "  ▾ 🦑", "    arm", "▾ 日本", "  東京"])
        #expect(Self.lines(Self.tree(["özellik/giriş", "x"], filters: ["ÖZEL"]).local) == ["▾ özellik", "  giriş"])
    }

    @Test func twoThousandBranchesAreQuick() {
        let names = (0..<2000).map { "team\($0 % 40)/area\($0 % 7)/topic-\($0)" }.sorted()
        let time = ContinuousClock().measure {
            #expect(Self.tree(names, filters: ["topic"]).local.filter { $0.ref != nil }.count == 2000)
        }
        #expect(time < .milliseconds(500)) // a few in practice; room for a busy machine
    }

    @Test func remembersClosedFoldersPerRepository() throws {
        let suite = "otto-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(ClosedFolders.load("/a", from: defaults).isEmpty)
        ClosedFolders.save(["heads//x//", "tags//y//"], for: "/a", in: defaults)
        ClosedFolders.save(["heads//z//"], for: "/b", in: defaults)
        #expect(ClosedFolders.load("/a", from: defaults) == ["heads//x//", "tags//y//"])
        ClosedFolders.save([], for: "/a", in: defaults) // all open, the default: nothing is kept
        #expect(defaults.dictionary(forKey: "closedFolders")?.keys.sorted() == ["/b"])
    }
}

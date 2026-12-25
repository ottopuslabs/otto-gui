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
                     head: String? = nil, pinned: Set<String> = []) -> BranchTree {
        BranchTree(.init(branches: local.map { branch($0, head: $0 == head) } + remote, tags: tags.map { TagRow(name: $0, id: $0) },
                         filters: filters, closed: closed, pinned: pinned))
    }

    /// One line per row: indented, "▾" for an open node, "▸" and the count for a closed one, "*" where the checked-out branch is.
    static func lines<Ref>(_ rows: [RefRow<Ref>]) -> [String] {
        rows.map { row in
            String(repeating: "  ", count: row.depth) + (row.ref != nil ? "" : row.open ? "▾ " : "▸\(row.count) ") + row.label + (row.hasHead ? "*" : "")
        }
    }

    /// The lines under the top node (Local, Remote, Tags), one level less in.
    static func inside<Ref>(_ rows: [RefRow<Ref>]) -> [String] {
        lines(rows).dropFirst().map { String($0.dropFirst(2)) }
    }

    @Test func topNodesCountWhatIsInThem() {
        let remote = ["origin/main", "origin/release/0.3.0", "upstream/main"].map { Self.branch($0, remote: $0.hasPrefix("o") ? "origin" : "upstream") }
        let tree = Self.tree(["main", "release/0.3.0"], remote: remote, tags: ["v1", "v2"], head: "main")
        #expect(Self.lines(tree.local).first == "▾ Local*")
        #expect(tree.local.first?.id == "heads//" && tree.local.first?.count == 2 && tree.local.first?.depth == 0)
        #expect(Self.lines(tree.remote) == ["▾ Remote", "  ▾ origin", "    main", "    ▾ release", "      0.3.0", "  ▾ upstream", "    main"])
        #expect(tree.remote.first?.count == 3)
        #expect(Self.lines(tree.tags) == ["▾ Tags", "  v1", "  v2"])
        // Closed, a top node is a single row.
        let closed = Self.tree(["main"], remote: remote, tags: ["v1"], closed: ["heads//", "remotes//", "tags//"], head: "main")
        #expect(Self.lines(closed.local) + Self.lines(closed.remote) + Self.lines(closed.tags) == ["▸1 Local*", "▸3 Remote", "▸1 Tags"])
        // Nothing to show: no node at all.
        #expect(Self.tree([]).local.isEmpty && Self.tree([]).remote.isEmpty && Self.tree([]).tags.isEmpty)
    }

    @Test func foldersNest() {
        let rows = Self.tree(["develop", "feature/login", "feature/search", "feature/ui/menu", "main"]).local
        #expect(Self.inside(rows) == ["develop", "▾ feature", "  login", "  search", "  ▾ ui", "    menu", "main"])
        #expect(rows.compactMap(\.ref?.name) == ["develop", "feature/login", "feature/search", "feature/ui/menu", "main"])
    }

    /// The checked-out branch is the first under Local; in a folder, the folder comes first and it leads it.
    @Test func theCheckedOutBranchIsOnTop() {
        let names = ["develop", "feature/login", "feature/search", "main"]
        #expect(Self.inside(Self.tree(names, head: "main").local) == ["main", "develop", "▾ feature", "  login", "  search"])
        #expect(Self.inside(Self.tree(names, head: "feature/search").local)
            == ["▾ feature*", "  search", "  login", "develop", "main"])
    }

    /// Worktrees are listed once there are several, and found by folder and by branch.
    @Test func worktreesAreAbove() {
        func worktree(_ path: String, _ branch: String?, current: Bool = false) -> WorktreeRow {
            WorktreeRow(path: path, branch: branch, head: "abc", isMain: current, isCurrent: current, locked: false, prunable: false)
        }
        let all = [worktree("/dev/shop", "main", current: true), worktree("/dev/shop.worktrees/login", "agent/login"), worktree("/tmp/try", nil)]
        func lines(_ worktrees: [WorktreeRow], filter: String = "", closed: Set<String> = []) -> [String] {
            Self.lines(BranchTree(.init(worktrees: worktrees, filters: [filter], closed: closed)).worktrees)
        }
        #expect(lines(all) == ["▾ Worktrees*", "  shop", "  login", "  try"])
        #expect(lines(all, closed: ["worktrees//"]) == ["▸3 Worktrees*"])
        #expect(lines(all, filter: "agent/") == ["▾ Worktrees", "  login"])
        #expect(lines(all, filter: "TRY") == ["▾ Worktrees", "  try"])
        #expect(lines([all[0]]).isEmpty)
    }

    /// Pinned branches have a node of their own, without folders, and leave Local and Remote.
    @Test func pinnedBranchesAreAbove() {
        let remote = ["origin/main", "origin/release/1"].map { Self.branch($0, remote: "origin") }
        let pinned: Set = ["heads/main", "heads/feature/login", "remotes/origin/release/1", "heads/deleted"]
        let tree = Self.tree(["develop", "feature/login", "feature/search", "main"], remote: remote, head: "main", pinned: pinned)
        #expect(Self.lines(tree.pinned) == ["▾ Pinned*", "  main", "  feature/login", "  origin/release/1"]) // the checked-out one first
        #expect(tree.pinned.first?.count == 3)
        #expect(Self.inside(tree.local) == ["develop", "▾ feature", "  search"])
        #expect(Self.inside(tree.remote) == ["▾ origin", "  main"])
        // Closed, filtered, and without pins: like the others.
        #expect(Self.lines(Self.tree(["main"], closed: ["pinned//"], head: "main", pinned: pinned).pinned) == ["▸1 Pinned*"])
        #expect(Self.inside(Self.tree(["feature/login", "main"], filters: ["LOG"], pinned: pinned).pinned) == ["feature/login"])
        #expect(Self.tree(["develop"], pinned: pinned).pinned.isEmpty)
        #expect(BranchTree.folders(of: "feature/login", pinned: pinned) == [tree.pinned[0].id])
    }

    /// A pinned folder moves to Pinned with all that is in it, and keeps its folders.
    @Test func foldersCanBePinned() {
        let remote = ["origin/feature/x", "origin/main"].map { Self.branch($0, remote: "origin") }
        let names = ["feature/login", "feature/ui/menu", "fix/a", "main"]
        let open = Self.tree(names, remote: remote, head: "main")
        #expect(open.local.filter { $0.ref == nil }.map { Pins.key(folder: $0.id) } == [nil, "heads/feature/", "heads/feature/ui/", "heads/fix/"])
        #expect(open.remote.filter { $0.ref == nil }.map { Pins.key(folder: $0.id) } == [nil, "remotes/origin/", "remotes/origin/feature/"])
        #expect(Pins.key(folder: "tags//v//") == nil && Pins.key(folder: "pinned//") == nil)

        var pinned: Set = ["heads/feature/", "remotes/origin/feature/", "heads/fix/a"]
        var tree = Self.tree(names, remote: remote, head: "feature/ui/menu", pinned: pinned)
        #expect(Self.lines(tree.pinned) == ["▾ Pinned*", "  ▾ feature*", "    ▾ ui*", "      menu", "    login", "  fix/a",
                                            "  ▾ origin/feature", "    x"])
        #expect(Self.inside(tree.local) == ["main"] && Self.inside(tree.remote) == ["▾ origin", "  main"])
        // In Pinned its key is the same, so it can be unpinned there; and a checkout opens the way to the branch.
        #expect(tree.pinned.filter { $0.ref == nil }.map { Pins.key(folder: $0.id) } == [nil, "heads/feature/", "heads/feature/ui/", "remotes/origin/feature/"])
        #expect(BranchTree.folders(of: "feature/ui/menu", pinned: pinned) == tree.pinned.prefix(3).map(\.id))
        // A folder or branch in a pinned folder can be pinned by itself.
        pinned = ["heads/feature/", "heads/feature/ui/", "heads/feature/login"]
        tree = Self.tree(names, pinned: pinned)
        #expect(Self.lines(tree.pinned) == ["▾ Pinned", "  feature/login", "  ▾ feature/ui", "    menu"])
        // A branch named like the folder isn't in it.
        #expect(Self.tree(["feature"], pinned: ["heads/feature/"]).pinned.isEmpty)
    }

    @Test func aLocalAndARemoteBranchOfOneNameArePinnedApart() {
        let remote = [Self.branch("origin/x", remote: "origin")]
        let one = Self.tree(["origin/x"], remote: remote, pinned: ["remotes/origin/x"])
        #expect(one.pinned.compactMap(\.ref?.remote) == [true] && one.local.count == 3 && one.remote.isEmpty)
        let both = Self.tree(["origin/x"], remote: remote, pinned: ["heads/origin/x", "remotes/origin/x"]).pinned
        #expect(both.count == 3 && Set(both.map(\.id)).count == 3)
    }

    @Test func aSingleBranchHasItsFolder() {
        #expect(Self.lines(Self.tree(["release/0.2.0"]).local) == ["▾ Local", "  ▾ release", "    0.2.0"])
    }

    /// A ref in a folder reads the last step of its name.
    @Test func refsShowWhatTheFoldersDoNot() {
        let remote = ["origin/release/0.3.0", "origin/main"].map { Self.branch($0, remote: "origin") }
        let tree = Self.tree(["release/0.1.0", "release/0.2.0"], remote: remote, tags: ["app/v1"])
        #expect(tree.local.compactMap { $0.ref == nil ? nil : $0.label } == ["0.1.0", "0.2.0"])
        #expect(tree.remote.compactMap { $0.ref == nil ? nil : $0.label } == ["0.3.0", "main"])
        #expect(tree.tags.compactMap { $0.ref == nil ? nil : $0.label } == ["v1"])
        // A remote with a "/" in its name, and one that is gone (its name unknown, taken from the branch's).
        var gone = Self.branch("old/feature/x", remote: "old")
        gone.remoteName = nil
        #expect(Self.inside(Self.tree([], remote: [Self.branch("my/team/main", remote: "my/team"), gone]).remote)
            == ["▾ old", "  ▾ feature", "    x", "▾ my/team", "  main"])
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
        #expect(Self.inside(Self.tree(["Zoo", "feature-a", "feature/x", "feature0", "main"]).local) == ["Zoo", "feature-a", "▾ feature", "  x", "feature0", "main"])
        // Tags come by version: a folder's are together all the same.
        #expect(Self.inside(Self.tree([], tags: ["v2", "app/2", "v1", "app/1"]).tags) == ["v2", "▾ app", "  2", "  1", "v1"])
    }

    @Test func remotesAreFolders() {
        let remote = [("my-fork/main", "my-fork"), ("my/team/feature/x", "my/team"), ("my/team/main", "my/team")].map { Self.branch($0.0, remote: $0.1) }
        #expect(Self.inside(Self.tree([], remote: remote).remote) == ["▾ my-fork", "  main", "▾ my/team", "  ▾ feature", "    x", "  main"])
    }

    @Test func aRemoteThatIsGoneKeepsItsBranches() {
        var left = Self.branch("old/main", remote: "old")
        left.remoteName = nil
        #expect(Self.inside(Self.tree([], remote: [left]).remote) == ["▾ old", "  main"])
    }

    @Test func aClosedFolderCountsAndShowsTheHead() {
        let names = ["bugfix/a", "feature/login", "feature/ui/menu", "feature/ui/sidebar", "main"]
        #expect(Self.inside(Self.tree(names, closed: ["heads//feature//", "heads//bugfix//"], head: "feature/ui/menu").local) == ["▸3 feature*", "▸1 bugfix", "main"])
        #expect(Self.inside(Self.tree(names, closed: ["heads//feature//ui//"], head: "feature/ui/menu").local)
            == ["▾ feature*", "  ▸2 ui*", "  login", "▾ bugfix", "  a", "main"])
    }

    /// The same folder name under a remote, or in the tags, opens and closes by itself.
    @Test func foldersOfDifferentPlacesAreDifferent() {
        let tree = Self.tree(["origin/x"], remote: [Self.branch("origin/x", remote: "origin")], tags: ["origin/x"], closed: ["heads//origin//"])
        #expect(Self.inside(tree.local) == ["▸1 origin"])
        #expect(Self.inside(tree.remote) == ["▾ origin", "  x"])
        #expect(Self.inside(tree.tags) == ["▾ origin", "  x"])
    }

    @Test func checkoutOpensEveryFolderAround() {
        #expect(BranchTree.folders(of: "main") == ["heads//"])
        let around = BranchTree.folders(of: "feature/ui/menu")
        #expect(around == ["heads//", "heads//feature//", "heads//feature//ui//"])
        #expect(Self.tree(["feature/ui/menu"], closed: Set(around)).local.map(\.id) == ["heads//"])
        #expect(Self.tree(["feature/ui/menu"], closed: [around[2]]).local.last?.id == around[2])
    }

    static func toggled(_ folder: String, _ local: [String], remote: [BranchRow] = [], tags: [String] = [], closed: Set<String> = []) -> Set<String> {
        BranchTree.toggled(folder, in: .init(branches: local.map { branch($0) } + remote, tags: tags.map { TagRow(name: $0, id: $0) }, closed: closed))
    }

    /// Local closed and opened again: the folders in it are closed, those elsewhere as they were.
    @Test func aFolderOpensWithThoseInItClosed() {
        let names = ["feature/login", "feature/ui/menu", "fix/a", "main"]
        let shut = Self.toggled("heads//", names, tags: ["v/1", "x"])
        #expect(shut == ["heads//", "heads//feature//", "heads//feature//ui//", "heads//fix//"])
        let open = Self.toggled("heads//", names, tags: ["v/1", "x"], closed: shut)
        #expect(Self.lines(Self.tree(names, closed: open).local) == ["▾ Local", "  ▸2 feature", "  ▸1 fix", "  main"])
        // A folder in it too, and only what is in that one.
        let feature = Self.toggled("heads//feature//", names, closed: open)
        #expect(Self.lines(Self.tree(names, closed: feature).local) == ["▾ Local", "  ▾ feature", "    login", "    ▸1 ui", "  ▸1 fix", "  main"])
        // Closed with the folders in it still open, as saved by an older version or at first: the same.
        #expect(Self.toggled("heads//", names, closed: ["heads//"]) == open)
    }

    /// The only remote is open in Remote; one of several is a folder like any other.
    @Test func aFolderAloneInAnotherStaysOpen() {
        let one = ["origin/feature/a", "origin/main"].map { Self.branch($0, remote: "origin") }
        let opened = Self.toggled("remotes//", ["main"], remote: one, closed: ClosedFolders.initial)
        #expect(opened == ["remotes//origin//feature//", "tags//"])
        #expect(Self.lines(Self.tree([], remote: one, closed: opened).remote) == ["▾ Remote", "  ▾ origin", "    ▸1 feature", "    main"])
        let two = one + [Self.branch("upstream/main", remote: "upstream")]
        #expect(Self.lines(Self.tree([], remote: two, closed: Self.toggled("remotes//", [], remote: two, closed: ["remotes//"])).remote)
            == ["▾ Remote", "  ▸2 origin", "  ▸1 upstream"])
        // Closed by hand, it stays closed.
        #expect(Self.toggled("remotes//", [], remote: one, closed: ["remotes//", "remotes//origin//"]).contains("remotes//origin//"))
    }

    /// Matches are found in Local, Remote and Tags alike, with every node around them open.
    @Test func filtersByTheFullNameInAnyCase() {
        let names = ["feature/login", "feature/ui/Menu", "main"]
        let remote = ["origin/feature/ui/menu", "origin/main"].map { Self.branch($0, remote: "origin") }
        let tree = Self.tree(names, remote: remote, tags: ["v1", "ui/1"], filters: ["", "UI/"])
        #expect(Self.lines(tree.local) == ["▾ Local", "  ▾ feature", "    ▾ ui", "      Menu"])
        #expect(Self.lines(tree.remote) == ["▾ Remote", "  ▾ origin", "    ▾ feature", "      ▾ ui", "        menu"])
        #expect(Self.lines(tree.tags) == ["▾ Tags", "  ▾ ui", "    1"])
        #expect(tree.local.first?.count == 1 && tree.remote.first?.count == 1) // counts what matches
        #expect(Self.inside(Self.tree(names, filters: ["menu"], closed: ["heads//feature//"]).local) == ["▸1 feature"])
        #expect(Self.inside(Self.tree(names, filters: ["feature", "log"]).local) == ["▾ feature", "  login"]) // both apply
        #expect(Self.tree(names, remote: remote, tags: ["v1"], filters: ["zzz"]).local.isEmpty)
        #expect(Self.tree(names, remote: remote, tags: ["v1"], filters: ["zzz"]).remote.isEmpty)
    }

    @Test func oddNames() {
        #expect(Self.inside(Self.tree(["a/b.c", "özellik/giriş", "🐙/🦑/arm", "日本/東京"]).local)
            == ["▾ a", "  b.c", "▾ özellik", "  giriş", "▾ 🐙", "  ▾ 🦑", "    arm", "▾ 日本", "  東京"])
        #expect(Self.inside(Self.tree(["özellik/giriş", "x"], filters: ["ÖZEL"]).local) == ["▾ özellik", "  giriş"])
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
        // First time: Local open, Remote and Tags closed.
        #expect(ClosedFolders.load("/a", from: defaults) == ["remotes//", "tags//"])
        let first = Self.tree(["main"], remote: [Self.branch("origin/main", remote: "origin")], tags: ["v1"], closed: ClosedFolders.load("/new", from: defaults))
        #expect(Self.lines(first.local) + Self.lines(first.remote) + Self.lines(first.tags) == ["▾ Local", "  main", "▸1 Remote", "▸1 Tags"])
        ClosedFolders.save(["heads//x//", "tags//y//"], for: "/a", in: defaults)
        ClosedFolders.save(["heads//z//"], for: "/b", in: defaults)
        #expect(ClosedFolders.load("/a", from: defaults) == ["heads//x//", "tags//y//"])
        ClosedFolders.save([], for: "/a", in: defaults) // all open: kept, not taken for the first time
        #expect(ClosedFolders.load("/a", from: defaults).isEmpty)
        #expect(ClosedFolders.load("/b", from: defaults) == ["heads//z//"])
    }

    /// The toolbar's branch menu: the sidebar's branches in one list, without worktrees and tags.
    @Test func theBranchMenuListsEveryBranch() {
        let remote = ["origin/feature/x", "origin/main"].map { Self.branch($0, remote: "origin") }
        let rows = Self.tree(["feature/login", "fix/a", "main"], remote: remote, tags: ["v1"], closed: ["remotes//"], head: "main", pinned: ["heads/fix/a"]).switchable
        #expect(Self.lines(rows) == ["▾ Pinned", "  fix/a", "▾ Local*", "  main", "  ▾ feature", "    login", "▸2 Remote"])
        #expect(Set(rows.map(\.id)).count == rows.count)
    }

    @Test func arrowKeysMoveThroughTheBranchMenu() {
        let names = ["feature/login", "main"]
        let rows = Self.tree(names, head: "main").switchable // Local, main, feature, login
        #expect(BranchTree.step(from: rows[1].id, by: 1, in: rows) == rows[2].id)
        #expect(BranchTree.step(from: rows[1].id, by: -1, in: rows) == rows[0].id)
        #expect(BranchTree.step(from: rows[0].id, by: -1, in: rows) == rows[0].id) // the ends hold
        #expect(BranchTree.step(from: rows[3].id, by: 1, in: rows) == rows[3].id)
        #expect(BranchTree.step(from: "gone", by: 1, in: rows) == rows[0].id && BranchTree.step(from: nil, by: -1, in: rows) == rows[3].id)
        #expect(BranchTree.step(from: nil, by: 1, in: []) == nil)
    }

    /// Return right after typing goes to the first match, not to the branch that is checked out already.
    @Test func returnTakesTheFirstMatch() {
        func start(_ filter: String, head: String?) -> String? {
            let rows = Self.tree(["feature/a", "feature/b", "main"], filters: [filter], head: head).switchable
            let id = BranchTree.start(in: rows, searching: !filter.isEmpty)
            return rows.first { $0.id == id }?.ref?.name
        }
        #expect(start("", head: "main") == "main")
        #expect(start("feature", head: "feature/a") == "feature/b")
        #expect(start("feature/a", head: "feature/a") == "feature/a")
        #expect(start("zzz", head: "main") == nil && start("", head: nil) == nil)
    }

    @Test func theBranchMenuRemembersItsOwnFolders() throws {
        let suite = "otto-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        ClosedFolders.save(["heads//x//"], for: "/a", .menu, in: defaults)
        #expect(ClosedFolders.load("/a", .menu, from: defaults) == ["heads//x//"])
        #expect(ClosedFolders.load("/a", from: defaults) == ClosedFolders.initial)
    }
}

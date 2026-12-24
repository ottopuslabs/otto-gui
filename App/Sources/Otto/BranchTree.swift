import Foundation
import OttoCore

/// A row of the sidebar's branch area: a branch or tag, or a folder of them. `feature/ui/menu` is the
/// row `menu` in the folder `ui` in the folder `feature`.
struct RefRow<Ref>: Identifiable {
    /// The way down to it. Folders end in "//", which git allows in no name: a folder `feature` and a
    /// branch `feature` are two rows.
    let id: String
    /// The last part of the name.
    let label: String
    /// Folders around it.
    let depth: Int
    /// Nil for a folder.
    let ref: Ref?
    /// For a folder: the refs in it, at any depth, and whether the checked-out branch is one of them.
    var count = 0
    var hasHead = false
    var open = false
}

extension RefRow {
    /// The rows for `refs` under a top node `title` (Local, Remote, Tags), without those inside a closed
    /// node; none at all without refs. Everything stays in the order it comes in, git's by name, with a
    /// folder where its first branch was: `develop`, `feature ▸`, `main`. A ref's row reads `label`,
    /// its full name: `release/0.3.0` inside `release` says what it is without the folders around.
    static func rows(_ refs: [Ref], in root: String, title: String, closed: Set<String>, path: (Ref) -> [String],
                     label: (Ref) -> String, isHead: (Ref) -> Bool = { _ in false }) -> [RefRow] {
        guard !refs.isEmpty else { return [] }
        let top = root + "//"
        var rows = [RefRow(id: top, label: title, depth: 0, ref: nil, count: refs.count, hasHead: refs.contains(where: isHead),
                           open: !closed.contains(top))]
        func add(_ refs: [(path: ArraySlice<String>, ref: Ref)], to parent: String, depth: Int) {
            var folders = Dictionary(grouping: refs.filter { $0.path.count > 1 }) { $0.path.first! }
            for (path, ref) in refs {
                let name = path.first ?? ""
                if path.count < 2 {
                    rows.append(RefRow(id: parent + name, label: label(ref), depth: depth, ref: ref))
                } else if let inside = folders.removeValue(forKey: name) {
                    let id = parent + name + "//"
                    let open = !closed.contains(id)
                    rows.append(RefRow(id: id, label: name, depth: depth, ref: nil, count: inside.count,
                                       hasHead: inside.contains { isHead($0.ref) }, open: open))
                    if open { add(inside.map { ($0.path.dropFirst(), $0.ref) }, to: id, depth: depth + 1) }
                }
            }
        }
        if rows[0].open { add(refs.map { (path($0)[...], $0) }, to: top, depth: 1) }
        return rows
    }
}

/// What the sidebar shows of a repository's refs: filtered, and in folders.
struct BranchTree {
    struct Input: Equatable {
        var branches: [BranchRow] = []
        var tags: [TagRow] = []
        var worktrees: [WorktreeRow] = []
        /// Names must contain all of them, in any case.
        var filters: [String] = []
        /// The ids of the folders that are closed.
        var closed: Set<String> = []
        /// The keys (`Pins.key`) of the pinned branches.
        var pinned: Set<String> = []
    }

    /// The main worktree first; none while it is the only one.
    let worktrees: [RefRow<WorktreeRow>]
    /// Each starts with its top node: Local, Remote (a folder per remote in it), Tags.
    /// Pinned branches, local and remote, are above them and without folders; not in Local or Remote as well.
    let pinned: [RefRow<BranchRow>]
    let local: [RefRow<BranchRow>]
    let remote: [RefRow<BranchRow>]
    let tags: [RefRow<TagRow>]

    init(_ input: Input) {
        // Found by folder and by branch. The path is one step: worktrees have no folders here.
        let trees = input.worktrees.count < 2 ? [] : input.worktrees.filter { Self.matches($0.name + "\n" + ($0.branch ?? ""), input.filters) }
        worktrees = RefRow.rows(trees, in: "worktrees", title: String(localized: "Worktrees"), closed: input.closed, path: { [$0.path] },
                                label: \.name, isHead: \.isCurrent)
        let matching = input.branches.filter { Self.matches($0.name, input.filters) }
        let branches = matching.filter { !input.pinned.contains(Pins.key($0)) }
        // The checked-out branch first, and the folder it is in: rows keep the order they come in.
        let pins = matching.filter { input.pinned.contains(Pins.key($0)) }
        // The key as the only step of the path: no folders, and a row each for a local and a remote branch of one name.
        pinned = RefRow.rows(pins.filter(\.isHead) + pins.filter { !$0.isHead && !$0.remote } + pins.filter(\.remote), in: "pinned",
                             title: String(localized: "Pinned"), closed: input.closed, path: { [Pins.key($0)] }, label: \.name, isHead: \.isHead)
        let local = branches.filter { !$0.remote }
        self.local = RefRow.rows(local.filter(\.isHead) + local.filter { !$0.isHead }, in: "heads", title: String(localized: "Local"), closed: input.closed,
                            path: { Self.path($0.name) }, label: \.name, isHead: \.isHead)
        let remotes = Dictionary(grouping: branches.filter(\.remote)) { $0.remoteName ?? "" }
        // A remote's own name can have a "/". Its node says which remote; the row doesn't again.
        func parts(_ b: BranchRow) -> (remote: String, rest: String) {
            guard let remote = b.remoteName else { let p = Self.path(b.name); return (p.first ?? "", p.dropFirst().joined(separator: "/")) }
            return (remote, String(b.name.dropFirst(remote.count + 1)))
        }
        remote = RefRow.rows(remotes.keys.sorted().flatMap { remotes[$0]! }, in: "remotes", title: String(localized: "Remote"),
                             closed: input.closed, path: { b in let p = parts(b); return [p.remote] + Self.path(p.rest) },
                             label: { parts($0).rest })
        tags = RefRow.rows(input.tags.filter { Self.matches($0.name, input.filters) }, in: "tags", title: String(localized: "Tags"),
                           closed: input.closed, path: { Self.path($0.name) }, label: \.name)
    }

    static func matches(_ name: String, _ filters: [String]) -> Bool {
        filters.allSatisfy { $0.isEmpty || name.localizedCaseInsensitiveContains($0) }
    }

    /// The ids of the nodes local branch `name` lies in, Local first; only Pinned when it is pinned.
    static func folders(of name: String, pinned: Bool = false) -> [String] {
        if pinned { return ["pinned//"] }
        var id = "heads//"
        return [id] + path(name).dropLast().map { id += $0 + "//"; return id }
    }

    /// The closed folders after a click on `folder`: it opens or closes, and those in it close, at any depth,
    /// so that it always opens as a short list. One that holds all there is around it (the only remote in
    /// Remote) stays as it was: alone in the list it would only be another click.
    static func toggled(_ folder: String, in input: Input) -> Set<String> {
        var all = input
        (all.filters, all.closed) = ([], [])
        let tree = BranchTree(all)
        func inside<Ref>(_ rows: [RefRow<Ref>]) -> [String] {
            var around: [Int] = [] // the counts of the folders on the way down
            return rows.compactMap { row in
                guard row.ref == nil else { return nil }
                around.removeLast(around.count - row.depth)
                defer { around.append(row.count) }
                return row.id != folder && row.id.hasPrefix(folder) && row.count != around.last ? row.id : nil
            }
        }
        // Worktrees and Pinned have no folders.
        return input.closed.union(inside(tree.local) + inside(tree.remote) + inside(tree.tags)).symmetricDifference([folder])
    }

    private static func path(_ name: String) -> [String] { name.split(separator: "/").map(String.init) }
}

/// The folders closed in each repository; all others are open.
enum ClosedFolders {
    private static let key = "closedFolders"
    /// A repository seen for the first time: its own branches in sight, the long lists of a remote's and the tags not.
    static let initial: Set<String> = ["remotes//", "tags//"]

    static func load(_ repo: String, from defaults: UserDefaults = .standard) -> Set<String> {
        (defaults.dictionary(forKey: key)?[repo] as? [String]).map(Set.init) ?? initial
    }

    static func save(_ closed: Set<String>, for repo: String, in defaults: UserDefaults = .standard) {
        var all = defaults.dictionary(forKey: key) ?? [:]
        all[repo] = closed.sorted() // even when empty: everything open isn't the first time's state
        defaults.set(all, forKey: key)
    }
}

/// The branches pinned to the top of the sidebar in each repository. By name, and kept when a branch
/// goes away: undoing the delete or rename brings its pin back too.
enum Pins {
    private static let key = "pinnedBranches"

    /// Local and remote apart: `origin/x` can be either.
    static func key(_ b: BranchRow) -> String { key(b.name, remote: b.remote) }
    static func key(_ name: String, remote: Bool) -> String { (remote ? "remotes/" : "heads/") + name }

    static func load(_ repo: String, from defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.dictionary(forKey: key)?[repo] as? [String] ?? [])
    }

    static func save(_ pins: Set<String>, for repo: String, in defaults: UserDefaults = .standard) {
        var all = defaults.dictionary(forKey: key) ?? [:]
        all[repo] = pins.isEmpty ? nil : pins.sorted()
        defaults.set(all, forKey: key)
    }
}

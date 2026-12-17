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
    /// The rows for `refs`, without those inside a folder of `closed`. Everything stays in the order it
    /// comes in, git's by name, with a folder where its first branch was: `develop`, `feature ▸`, `main`.
    static func rows(_ refs: [Ref], in root: String, closed: Set<String>, path: (Ref) -> [String],
                     isHead: (Ref) -> Bool = { _ in false }) -> [RefRow] {
        var rows: [RefRow] = []
        func add(_ refs: [(path: ArraySlice<String>, ref: Ref)], to parent: String, depth: Int) {
            var folders = Dictionary(grouping: refs.filter { $0.path.count > 1 }) { $0.path.first! }
            for (path, ref) in refs {
                let label = path.first ?? ""
                if path.count < 2 {
                    rows.append(RefRow(id: parent + label, label: label, depth: depth, ref: ref))
                } else if let inside = folders.removeValue(forKey: label) {
                    let id = parent + label + "//"
                    let open = !closed.contains(id)
                    rows.append(RefRow(id: id, label: label, depth: depth, ref: nil, count: inside.count,
                                       hasHead: inside.contains { isHead($0.ref) }, open: open))
                    if open { add(inside.map { ($0.path.dropFirst(), $0.ref) }, to: id, depth: depth + 1) }
                }
            }
        }
        add(refs.map { (path($0)[...], $0) }, to: root + "//", depth: 0)
        return rows
    }
}

/// What the sidebar shows of a repository's refs: filtered, and in folders.
struct BranchTree {
    struct Input: Equatable {
        var branches: [BranchRow] = []
        var tags: [TagRow] = []
        /// Names must contain all of them, in any case.
        var filters: [String] = []
        /// The ids of the folders that are closed.
        var closed: Set<String> = []
    }

    let local: [RefRow<BranchRow>]
    /// A folder per remote at the top.
    let remote: [RefRow<BranchRow>]
    let tags: [RefRow<TagRow>]

    init(_ input: Input) {
        let branches = input.branches.filter { Self.matches($0.name, input.filters) }
        local = RefRow.rows(branches.filter { !$0.remote }, in: "heads", closed: input.closed, path: { Self.path($0.name) }, isHead: \.isHead)
        let remotes = Dictionary(grouping: branches.filter(\.remote)) { $0.remoteName ?? "" }
        remote = RefRow.rows(remotes.keys.sorted().flatMap { remotes[$0]! }, in: "remotes", closed: input.closed, path: { b in
            // A remote's own name can have a "/".
            guard let remote = b.remoteName else { return Self.path(b.name) }
            return [remote] + Self.path(String(b.name.dropFirst(remote.count + 1)))
        })
        tags = RefRow.rows(input.tags.filter { Self.matches($0.name, input.filters) }, in: "tags", closed: input.closed, path: { Self.path($0.name) })
    }

    static func matches(_ name: String, _ filters: [String]) -> Bool {
        filters.allSatisfy { $0.isEmpty || name.localizedCaseInsensitiveContains($0) }
    }

    /// The ids of the folders local branch `name` lies in.
    static func folders(of name: String) -> [String] {
        var id = "heads//"
        return path(name).dropLast().map { id += $0 + "//"; return id }
    }

    private static func path(_ name: String) -> [String] { name.split(separator: "/").map(String.init) }
}

/// The folders closed in each repository; all others are open.
enum ClosedFolders {
    private static let key = "closedFolders"

    static func load(_ repo: String, from defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.dictionary(forKey: key)?[repo] as? [String] ?? [])
    }

    static func save(_ closed: Set<String>, for repo: String, in defaults: UserDefaults = .standard) {
        var all = defaults.dictionary(forKey: key) ?? [:]
        all[repo] = closed.isEmpty ? nil : closed.sorted()
        defaults.set(all, forKey: key)
    }
}

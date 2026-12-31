import Foundation
import os

/// Words a failed git command: what is in the way and what to do, in the app's language. What isn't known here
/// stays in git's own words, without its hints and progress. Git answers in English, whatever the Mac's language
/// (the core sets LC_ALL=C).
enum GitMessages {
    static func text(_ raw: String) -> String {
        // The core's own sentence before or after git's words stays as it is.
        if let own = raw.range(of: "\n\nPutting things back failed too:") {
            return text(String(raw[..<own.lowerBound])) + raw[own.lowerBound...]
        }
        if let gap = raw.range(of: "\n\n") {
            let own = raw[..<gap.lowerBound]
            if own.hasPrefix("Couldn't undo ") || own.hasSuffix(" is still there:") || own.contains(", but not on ") {
                return own + "\n\n" + text(String(raw[gap.upperBound...]))
            }
        }
        let shown = known(raw) ?? cleaned(raw)
        if shown != raw { last.withLock { $0 = (shown, raw) } }
        return shown
    }

    /// All of what git said, if `shown` was made of it.
    static func original(of shown: String?) -> String? {
        guard let shown else { return nil }
        return last.withLock { shown.contains($0.shown) && !$0.shown.isEmpty ? $0.raw : nil }
    }

    // ponytail: only the newest one, which is what an alert shows; a list if two alerts can ever wait.
    private static let last = OSAllocatedUnfairLock(initialState: (shown: "", raw: ""))

    /// The first that fits counts, so the more certain ones come first.
    private static func known(_ raw: String) -> String? {
        let said = raw.lowercased()
        func has(_ parts: String...) -> Bool { parts.contains { said.contains($0) } }

        if has(".lock': file exists") {
            return String(localized: "Another program is changing this repository, such as an agent or a terminal. Try again in a moment.")
        }
        if has("no space left on device") { return String(localized: "The disk is full. Make some room, then try again.") }

        // The working tree
        if has("conflict (", "automatic merge failed") {
            return list(String(localized: "Your changes and the new ones conflict. Resolve the conflicts, then continue."), all(#"Merge conflict in (.+)"#, raw))
        }
        if has("you have unmerged files", "unresolved conflict", "resolve your current index first") {
            return String(localized: "There are conflicts that aren't resolved yet. Resolve them first.")
        }
        if has("untracked working tree files would be") {
            return list(String(localized: "Files that git doesn't track yet are in the way. Commit, move or delete them first."), indented(raw))
        }
        if has("your local changes to the following files would be overwritten") {
            return list(String(localized: "Your uncommitted changes are in the way. Commit or stash them first."), indented(raw))
        }
        if has("you have unstaged changes", "index contains uncommitted changes") {
            return String(localized: "Your uncommitted changes are in the way. Commit or stash them first.")
        }
        if let found = first(#"cannot switch branch while (\S+)"#, raw) {
            return String(localized: "You can't switch branches during this: \(found[0]). Finish or stop it first.")
        }
        if has("nothing to commit", "nothing added to commit", "no changes added to commit") { return String(localized: "There is nothing to commit.") }

        // Committing
        if has("please tell me who you are", "empty ident name") {
            return String(localized: "Git doesn't know your name and email yet. Enter them at the bottom of the sidebar, then try again.")
        }
        if has("failed to sign the data", "signing failed", "couldn't load public key", "couldn't find key in agent") {
            return String(localized: "The commit couldn't be signed. Check your signing key, or turn signing off in git's settings.")
        }

        // Branches, tags and worktrees
        if let found = first(#"cannot delete branch '(.+)' (?:used by worktree|checked out) at '(.+)'"#, raw) {
            return String(localized: "\(found[0]) can't be deleted while it is checked out in \(found[1]).")
        }
        if let found = first(#"'(.+)' is already (?:used by worktree|checked out) at '(.+)'"#, raw) {
            return String(localized: "\(found[0]) is already checked out in another worktree: \(found[1])")
        }
        if let found = first(#"[Aa] branch named '(.+)' already exists"#, raw) { return String(localized: "There is already a branch named \(found[0]).") }
        if let found = first(#"tag '(.+)' already exists"#, raw) { return String(localized: "There is already a tag named \(found[0]).") }
        if let found = first(#"'(.*)' is not a valid (?:branch|tag) name"#, raw) {
            return String(localized: "“\(found[0])” can't be a name in git. Leave out spaces and characters such as ~ ^ : ? *")
        }
        if let found = first(#"'refs/(?:heads|tags)/([^']+)' exists; cannot create 'refs/(?:heads|tags)/([^']+)'"#, raw) {
            return String(localized: "\(found[1]) can't be created because \(found[0]) exists. Git keeps names like folders and files, so one can't be inside the other.")
        }
        if let found = first(#"[Bb]ranch '(.+)' is not fully merged"#, raw) {
            return String(localized: "\(found[0]) has commits that aren't merged. Force Delete deletes it anyway.")
        }
        if let found = first(#"'(.+)' contains modified or untracked files"#, raw) {
            return String(localized: "The worktree \(found[0]) has uncommitted changes. Commit them or discard them first.")
        }
        if has("no tracking information for the current branch") {
            return String(localized: "This branch isn't connected to one on the remote, so there is nothing to pull. Push it first.")
        }
        if has("unrelated histories") { return String(localized: "The two branches have no commit in common, so git doesn't merge them.") }
        if let found = first(#"destination path '(.+)' already exists"#, raw) {
            return String(localized: "There is already a folder named \(found[0]) there, and it isn't empty. Choose another place.")
        }

        // What the remote answers to a push. Its own words say which rule it was.
        if has("stale info") { return String(localized: "Somebody pushed to this branch since your last fetch, so nothing was overwritten. Fetch and look at what is new.") }
        if has("non-fast-forward)", "(fetch first)") { return String(localized: "The remote has commits you don't have yet. Pull first, then push again.") }
        if has("not possible to fast-forward") {
            return String(localized: "You and the remote both have new commits, and git's settings here only allow a pull that needs no merge.")
        }
        if has("[remote rejected]") {
            let words = remote(raw).joined(separator: "\n")
            let reason = words.isEmpty ? first(#"\[remote rejected\].*\((.+)\)"#, raw)?[0] ?? "" : words
            return String(localized: "The remote refused the push.") + (reason.isEmpty ? "" : "\n\n" + reason)
        }

        // Reaching the remote. "Could not read from remote repository" ends most of these and says nothing itself.
        let host = first(#"https?://(?:[^/@\s']*@)?([^/\s']+)"#, raw)?[0]
        if has("host key verification failed") {
            return String(localized: "The remote's SSH key is not known on this Mac, or it has changed. Check with its owner that the key is right, then connect once in Terminal.")
        }
        if has("permission denied (publickey") {
            let host = first(#"(?:\S+@)?(\S+): Permission denied \(publickey"#, raw)?[0] ?? String(localized: "The remote")
            return String(localized: "\(host) didn't accept your SSH key. Check that the key is loaded on this Mac and added to your account.")
        }
        if has("terminal prompts disabled", "authentication failed", "could not read username", "could not read password") {
            return String(localized: "Git couldn't sign in to \(host ?? String(localized: "the remote")). Sign in once in Terminal, then try again.")
        }
        if has("could not resolve host", "failed to connect to", "couldn't connect to server", "connection refused", "timed out", "network is unreachable", "no route to host") {
            return String(localized: "The remote can't be reached. Check your connection or VPN, then try again.")
        }
        if has("returned error: 403", "write access to repository not granted") || first(#"Permission to \S+ denied"#, raw) != nil {
            return String(localized: "Your account isn't allowed to do this on the remote. Ask its owner for access.")
        }
        if has("repository not found", "does not appear to be a git repository") || first(#"repository '.+' not found"#, raw) != nil {
            return String(localized: "The remote repository wasn't found. Check its address, and that your account can see it.")
        }
        return nil
    }

    /// Without hints, progress and prefixes. All of it if nothing is left then.
    static func cleaned(_ raw: String) -> String {
        let noise = #"^(hint:.*|To \S+|From \S+|Aborting|Auto-merging .*|Updating [0-9a-f]+\.\.[0-9a-f]+|error: failed to push some refs to .*|Warning: Permanently added .*|remote: (Enumerating|Counting|Compressing|Resolving|Total) .*|\s+[0-9a-f]+\.\.\.?[0-9a-f]+\s.*->.*|\s[*+-] \[.*->.*)$"#
        var lines: [String] = []
        for line in raw.components(separatedBy: "\n") {
            let end = String(line.split(separator: "\r").last ?? "") // progress writes over itself
            if end.range(of: noise, options: .regularExpression) != nil { continue }
            let text = end.replacingOccurrences(of: #"^(error|fatal|remote): ?"#, with: "", options: .regularExpression)
            if text.trimmingCharacters(in: .whitespaces).isEmpty, lines.last?.isEmpty != false { continue }
            lines.append(text.trimmingCharacters(in: .whitespaces).isEmpty ? "" : text)
        }
        // A hook can say a lot, and its end tells what failed.
        if lines.count > 14 { lines = ["…"] + lines.suffix(13) }
        let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? raw : text
    }

    private static func remote(_ raw: String) -> [String] {
        cleaned(raw.components(separatedBy: "\n").filter { $0.hasPrefix("remote:") }.joined(separator: "\n"))
            .components(separatedBy: "\n").filter { !$0.isEmpty }
    }

    private static func indented(_ raw: String) -> [String] {
        raw.components(separatedBy: "\n").filter { $0.hasPrefix("\t") }.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func list(_ sentence: String, _ files: [String]) -> String {
        guard !files.isEmpty else { return sentence }
        let more = files.count > 8 ? ["…"] : []
        return sentence + "\n\n" + (files.prefix(8) + more).joined(separator: "\n")
    }

    private static func all(_ pattern: String, _ text: String) -> [String] { matches(pattern, text).compactMap(\.first) }
    private static func first(_ pattern: String, _ text: String) -> [String]? { matches(pattern, text).first }
    /// The groups of each match.
    private static func matches(_ pattern: String, _ text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { m in
            (1..<max(1, m.numberOfRanges)).map { Range(m.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
        }
    }
}

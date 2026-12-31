import Foundation
import Testing
@testable import Otto

/// What git 2.x really says (LC_ALL=C), and what the app makes of it.
struct GitMessagesTests {
    @Test func aRefusedPushSaysToPullFirst() {
        let raw = """
        To ../r.git
         ! [rejected]        main -> main (non-fast-forward)
        error: failed to push some refs to '../r.git'
        hint: Updates were rejected because the tip of your current branch is behind
        hint: its remote counterpart. If you want to integrate the remote changes,
        """
        let shown = GitMessages.text(raw)
        #expect(shown == "The remote has commits you don't have yet. Pull first, then push again.")
        #expect(GitMessages.text(raw.replacingOccurrences(of: "non-fast-forward", with: "stale info")).hasPrefix("Somebody pushed"))
    }

    @Test func filesInTheWayAreNamed() {
        let changed = "From ../r\n   fc77452..88637ea  main       -> origin/main\nerror: Your local changes to the following files would be overwritten by merge:\n\tsrc/a b.txt\n\tf\nPlease commit your changes or stash them before you merge.\nAborting"
        #expect(GitMessages.text(changed) == "Your uncommitted changes are in the way. Commit or stash them first.\n\nsrc/a b.txt\nf")
        let untracked = "error: The following untracked working tree files would be overwritten by checkout:\n" + (1...10).map { "\tf\($0)\n" }.joined() + "Please move or remove them before you switch branches.\nAborting"
        let shown = GitMessages.text(untracked)
        #expect(shown.hasPrefix("Files that git doesn't track") && shown.hasSuffix("f8\n…"))
        #expect(GitMessages.text("From ../r\nCONFLICT (content): Merge conflict in f").hasSuffix("continue.\n\nf"))
    }

    @Test func theRemotesOwnReasonStays() {
        let raw = "remote: error: GH006: Protected branch update failed for refs/heads/main.        \nremote: \nTo github.com:a/b.git\n ! [remote rejected] main -> main (protected branch hook declined)\nerror: failed to push some refs to 'github.com:a/b.git'"
        let shown = GitMessages.text(raw)
        #expect(shown.hasPrefix("The remote refused the push.\n\n") && shown.contains("GH006") && !shown.contains("[remote"))
        #expect(GitMessages.text(" ! [remote rejected] a -> a (hook declined)") == "The remote refused the push.\n\nhook declined")
    }

    @Test func remotesThatDontAnswer() {
        let tail = "\nfatal: Could not read from remote repository.\n\nPlease make sure you have the correct access rights\nand the repository exists."
        #expect(GitMessages.text("fatal: could not read Username for 'https://me@example.com': terminal prompts disabled").contains("sign in to example.com."))
        #expect(GitMessages.text("git@example.com: Permission denied (publickey)." + tail).hasPrefix("example.com didn't accept your SSH key"))
        #expect(GitMessages.text("Host key verification failed." + tail).contains("SSH key is not known"))
        #expect(GitMessages.text("fatal: '/nope/x.git' does not appear to be a git repository" + tail).contains("wasn't found"))
        #expect(GitMessages.text("fatal: unable to access 'https://x.invalid/': Could not resolve host: x.invalid").contains("can't be reached"))
    }

    @Test func namesAreFilledIn() {
        #expect(GitMessages.text("fatal: a branch named 'other' already exists") == "There is already a branch named other.")
        #expect(GitMessages.text("fatal: 'other' is already used by worktree at '/w'") == "other is already checked out in another worktree: /w")
        #expect(GitMessages.text("error: cannot delete branch 'main' used by worktree at '/a'") == "main can't be deleted while it is checked out in /a.")
        #expect(GitMessages.text("fatal: cannot lock ref 'refs/heads/x/y': 'refs/heads/x' exists; cannot create 'refs/heads/x/y'").hasPrefix("x/y can't be created because x exists."))
    }

    @Test func whatIsNotKnownStaysInGitsWords() {
        #expect(GitMessages.text("To repair it, read the guide\nlint failed: f:1 bad") == "To repair it, read the guide\nlint failed: f:1 bad")
        #expect(GitMessages.text("fatal: something new\nhint: try this") == "something new")
        #expect(GitMessages.text("hint: only this") == "hint: only this")
        let hook = GitMessages.text((1...40).map { "line \($0)" }.joined(separator: "\n"))
        #expect(hook.hasPrefix("…\n") && hook.hasSuffix("line 40"))
    }

    @Test func theCoresSentenceAroundGitsWordsStays() {
        let git = "fatal: unable to access 'https://x/': Could not resolve host: x"
        #expect(GitMessages.text("feat was deleted here, but not on origin:\n\n\(git)").hasPrefix("feat was deleted here, but not on origin:\n\nThe remote can't be reached"))
        let back = GitMessages.text("\(git)\n\nPutting things back failed too: x\nYour files are in the checkpoint.")
        #expect(back.hasPrefix("The remote can't be reached") && back.hasSuffix("Your files are in the checkpoint."))
    }
}

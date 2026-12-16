# Changelog

User-visible changes per version. The release workflow uses the matching section as the release notes.

## Unreleased

## 0.1.0

First release.

- One screen: history with a commit graph, and the working tree or the selected commit's files and diff below it, or beside it (Settings)
- Glass panels over a translucent window; code sits on a solid sheet so it stays easy to read
- A native toolbar in separate glass groups: repository and branch, sync, undo with checkpoints and worktrees, search; it shows what is running and what just finished, and in full screen the way out
- Sidebar: history scope, branches and tags, and your git profile (name, email, remotes, settings) at the bottom
- Right-click a commit: cherry-pick it (or several selected ones), reset the branch to it (soft, mixed, hard), new branch from it; double-click fills the window with its full change, and Esc or the back button returns
- Right-click a commit's file: apply only that file's change, or restore the file as it was in the commit
- Diffs scroll sideways with the line numbers kept in place, both sides of a split together
- Graft's own look: monochrome, in black and white that follow light and dark mode, with the "Union" mark (a lane joining the trunk at a commit) on a graphite icon and in the toolbar; colour is kept for meaning only (diff, file status, graph lanes and the refs on them)
- Code in colour: keywords, strings, types and comments, with one line number per line and the place in the file above each hunk
- Diff viewer with unified and split views (Auto picks split when there is room), word highlights and line wrapping; smooth on huge diffs
- The history shrinks while you read a diff or write a commit and comes back when you return to it; it never grows taller than its rows
- Stage, unstage and discard files, hunks or selected lines; live refresh while an agent works
- Commit with summary and description, amend
- Search commits by hash, author, message or branch; filter branches and tags
- History of all branches, local branches only, or the current branch
- Branches: local, remote (per remote) and tags; checkout, create, delete; drag a branch onto another to merge or rebase
- Fetch, pull, push (force with lease)
- Undo for every local operation, and checkpoints of the working tree
- AI commit messages and AI conflict resolution through the installed `claude` / `codex` CLI
- Per-repository AI switch, `.graftignore` and a built-in deny list for secrets
- Stash all changes or one file, see what is in each stash in the sidebar, and pop, apply or delete it
- Repositories: click the name at the top of the sidebar to switch or add one; add a folder (drop it in, or let Graft create a repository there), clone an address, or pick one found on this Mac, also on first launch
- A commit message you started is kept while you look at commits or other repositories
- Open files in the editor you choose in Settings, or in a different one per repository
- Worktrees, one window per repository, Settings
- Universal DMG and Homebrew cask

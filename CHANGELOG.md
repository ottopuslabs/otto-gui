# Changelog

User-visible changes per version. The release workflow uses the matching section as the release notes.

## Unreleased

## 0.1.0

First release.

- One screen: history with a commit graph above, the working tree or the selected commit's files and diff below
- Glass panels over a translucent window; code sits on a solid sheet so it stays easy to read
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
- Worktrees, one window per repository, Settings
- Universal DMG and Homebrew cask

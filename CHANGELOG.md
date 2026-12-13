# Changelog

User-visible changes per version. The release workflow uses the matching section as the release notes.

## Unreleased

## 0.1.0

First release.

- One screen: history with a commit graph above, the working tree or the selected commit's files and diff below
- Diff viewer with unified and split views, word highlights and line wrapping; smooth on huge diffs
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

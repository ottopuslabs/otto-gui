# Strand

Fast, native macOS Git client built for working alongside AI coding agents.
Rust core (gitoxide for reads, `git` CLI for writes) + SwiftUI shell.
AI features (conflict resolution, commit messages) run through your installed
`claude` / `codex` CLI and its existing login — no API keys.

Design: [docs/DESIGN.md](docs/DESIGN.md) · Branching & releases: [docs/RELEASING.md](docs/RELEASING.md)

## Status

0.1.0 in progress (`release/0.1.0`):

- **Changes:** staged / unstaged / untracked files, diff viewer; stage, unstage and discard
  whole files, single hunks or selected lines
- **Commit:** message box (⌘↩), amend; hooks and signing run as configured
- **History:** all branches, remotes and tags with a commit graph
- **Branches:** checkout (remote branches get a tracking branch), create, delete; ahead/behind
- **Sync:** fetch, pull (your `pull.rebase` / `pull.ff`), push (upstream set on first push, force with lease)
- **Undo (⌥⌘Z):** every operation except push and fetch; discard is undoable too
- **Checkpoints (⇧⌘K):** snapshot the working tree before letting an agent loose, restore any time
- **Live refresh:** the UI follows file and ref changes (e.g. an AI agent working in the repo);
  git-ignored files such as build output are skipped

## Build

Requires Rust (stable) and Xcode 16+.

```sh
./scripts/build-core.sh        # Rust core → App/StrandCoreFFI.xcframework + Swift bindings
swift run --package-path App   # or: open App/Package.swift
cargo test                     # core tests (macOS, Linux, Windows)
```

## License

[Functional Source License 1.1, Apache 2.0 Future License](LICENSE.md) (FSL-1.1-ALv2).
Free for any use except offering a competing product; each release becomes Apache-2.0 two years after it ships.

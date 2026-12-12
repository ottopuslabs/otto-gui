# Strand

**English** · [Türkçe](README.tr.md)

Fast, native macOS Git client built for working alongside AI coding agents.
Rust core (gitoxide for reads, `git` CLI for writes) + SwiftUI shell.
AI features (conflict resolution, commit messages) run through your installed
`claude` / `codex` CLI and its existing login — no API keys.

Design: [docs/DESIGN.md](docs/DESIGN.md) (Turkish) · Branching & releases: [docs/RELEASING.md](docs/RELEASING.md) ·
Contributing: [CONTRIBUTING.md](CONTRIBUTING.md) · Changes: [CHANGELOG.md](CHANGELOG.md)

## Install

```sh
brew install --cask __ORG__/tap/strand           # latest release
brew install --cask __ORG__/tap/strand@beta      # newest build, release candidates included
brew install --cask __ORG__/tap/strand@0.1.0     # one specific version
```

Or download `Strand-<version>.dmg` from [Releases](https://github.com/__ORG__/strand/releases)
and drag Strand to Applications. Every version keeps its own release page and cask, so older
versions stay installable.

Requirements: macOS 14 or later, git. AI features need Claude Code or the Codex CLI, signed in.

> **Unsigned builds.** Until releases are notarized with a Developer ID, macOS blocks the app on
> first launch. The Homebrew cask clears the quarantine flag for you. With the DMG, open it once,
> then choose **System Settings → Privacy & Security → Open Anyway**.

## Features

- **Changes:** staged / unstaged / untracked files, diff viewer; stage, unstage and discard
  whole files, single hunks or selected lines
- **Commit:** message box (⌘↩), amend; hooks and signing run as configured
- **History:** all branches, remotes and tags with a commit graph
- **Branches:** checkout (remote branches get a tracking branch), create, delete; ahead/behind
- **Sync:** fetch, pull (your `pull.rebase` / `pull.ff`), push (upstream set on first push, force with lease)
- **Undo (⌥⌘Z):** every operation except push and fetch; discard is undoable too
- **Checkpoints (⇧⌘K):** snapshot the working tree before letting an agent loose, restore any time
- **AI commit messages (⌥⌘G):** written from the staged diff in your repository's style
- **AI conflict resolution:** a proposal per conflict region with an explanation and confidence;
  you review every file before it is staged. "Resolve All" prepares proposals for every file.
- **Merge & rebase:** start from the branch menu; conflicts show region by region with Continue / Abort
- **Worktrees:** one checkout per agent task from the Worktrees toolbar menu; each opens in its own
  window, and windows merge into tabs
- **Settings (⌘,):** preferred agent, commit-graph maintenance; Repository menu: AI on/off, `.strandignore`
- **Live refresh:** the UI follows file and ref changes (e.g. an AI agent working in the repo);
  git-ignored files such as build output are skipped

## AI and privacy

Strand runs your installed **Claude Code** (`claude`) or **Codex** (`codex`) CLI headless, so it
uses the account you are already signed in with. No API key, and the app never reads a token.
Requests run without tools, in an empty directory, and get only what the feature needs: the
staged diff, or the conflict regions with their context. Nothing is staged without your approval.

Keeping code away from AI:

```sh
git config strand.ai false      # turn AI off for one repository
```

Files matching `.env*`, `*.pem`, `*.key`, `*.p12`, `id_rsa*`, `id_ed25519*`, `secrets/**`,
`.npmrc`, `.netrc` are never sent. Add your own patterns, one per line, in a `.strandignore` file
at the repository root. Strand has no telemetry.

## Build from source

Requires Rust (stable) and Xcode 16+.

```sh
./scripts/build-core.sh        # Rust core → App/StrandCoreFFI.xcframework + Swift bindings
swift run --package-path App   # or: open App/Package.swift
cargo test                     # core tests (macOS, Linux, Windows)
./scripts/package.sh           # build/Strand.app + build/Strand-<version>.dmg
```

Real AI round trips (use your Claude login) are opt-in tests:
`cargo test -p strand-core real_claude -- --ignored --nocapture`

## License

[Functional Source License 1.1, Apache 2.0 Future License](LICENSE.md) (FSL-1.1-ALv2).
Free for any use, including at work, except offering a competing product; each release becomes
Apache-2.0 two years after it ships.

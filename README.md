<p align="center">
  <img src="docs/images/icon.png" width="120" alt="Otto: a one-eyed octopus whose arms are branches">
</p>
<h1 align="center">Otto</h1>
<p align="center">A fast, native Git client for the Mac, made for working alongside AI coding agents.</p>
<p align="center"><b>English</b> · <a href="README.tr.md">Türkçe</a></p>

![The history with its commit graph, and below it the changed files, a commit message written by AI and the diff](docs/images/hero.png)

Agents write a lot of code quickly. Otto is where you look at it, keep what is good and take back the rest:

- **Review fast.** Walk every change with ↑ and ↓, file after file; stage hunks or single lines.
- **Undo anything.** Commits, merges, resets, even discarded changes come back with ⌥⌘Z. Take a checkpoint
  before letting an agent loose.
- **Stay current.** The window follows the repository while an agent works in it.
- **Use the AI you already have.** Commit messages and conflict proposals run through your installed
  `claude` or `codex` and its login. There is no API key to enter.

### Conflicts, with a proposal for each one

Otto shows both sides and the AI's merge of them, with its reasons and how sure it is. Nothing is staged until
you have looked at it.

![A merge conflict with both sides, the AI's result between them and an explanation below](docs/images/conflict.png)

### Two layouts, light and dark

The history above the files and diff, or in a column beside them.

![The light theme with the history in a column on the left and a commit's diff on the right](docs/images/columns.png)

## Install

> **Otto is new.** Version 0.1.0 is being prepared. Until it appears under
> [Releases](https://github.com/ottopuslabs/otto-gui/releases), [build it from source](#build-from-source).

```sh
brew install --cask ottopuslabs/tap/otto           # latest release
brew install --cask ottopuslabs/tap/otto@beta      # newest build, release candidates included
brew install --cask ottopuslabs/tap/otto@0.1.0     # one specific version
```

Or download `Otto-<version>.dmg` from [Releases](https://github.com/ottopuslabs/otto-gui/releases)
and drag Otto to Applications. Every version keeps its own release page and cask, so older
versions stay installable.

Requirements: macOS 14 or later, git. AI features need Claude Code or the Codex CLI, signed in.

> **Unsigned builds.** Until releases are notarized with a Developer ID, macOS blocks the app on
> first launch. The Homebrew cask clears the quarantine flag for you. With the DMG, open it once,
> then choose **System Settings → Privacy & Security → Open Anyway**.

## Features

- **Changes:** staged / unstaged / untracked files, diff viewer; stage, unstage and discard
  whole files, single hunks or selected lines
- **Commit:** message box (⌘↩), amend; hooks and signing run as configured
- **One screen:** the history with its commit graph on top; below it the working tree (files, commit box,
  diff) or the selected commit (message, author, parents, files, diff). ↑/↓ walks the history, ⌥⌘↩ hides it
- **Diff:** unified or split (Auto picks split when there is room), changed words highlighted, line
  wrapping, sideways scrolling with the line numbers kept in place; smooth on 20 000-line diffs
- **Full change:** double-click a commit to fill the window with its files and diff; Esc goes back
- **Repositories:** click the repository's name to switch or add one: a folder, a clone, or one found on your Mac
- **Stashes:** set changes aside (⇧⌘S), browse them in the sidebar, pop, apply or delete them, all undoable
- **Two layouts:** the history above the files and diff, or in a column beside them (Settings)
- **Your editor:** choose the app files open in (Settings), or a different one per repository (profile)
- **Commit actions (right-click in the history):** cherry-pick one or several selected commits, reset the
  branch to a commit (keep changes staged, keep them unstaged, or discard them), new branch from a commit.
  Right-click a file of a commit to apply only that file's change, or restore the file as it was there
- **Step through changes (↑/↓):** from change to change in a file, then on to the next file. F7 / ⇧F7 and
  the arrows in the diff's header do the same; ⌥↑/⌥↓ in the file list skip to the next file
- **Profile (bottom left):** your git name and email (global or for this repository), remotes, repository settings
- **Search (toolbar, ⌘F):** commits by hash, author, message or branch (`sha:` `author:` `msg:` `branch:`
  narrow it); the sidebar filters as you type
- **History scope (sidebar):** all branches, local branches only, or the current branch
- **Branches:** local, remote (grouped per remote) and tags; checkout (remote branches get a tracking branch),
  create, delete; ahead/behind. Drag a branch onto a local branch to merge it in or rebase onto it
- **Sync:** fetch, pull (your `pull.rebase` / `pull.ff`), push (upstream set on first push, force with lease)
- **Undo (⌥⌘Z):** every operation except push and fetch; discard is undoable too
- **Checkpoints (⇧⌘K):** snapshot the working tree before letting an agent loose, restore any time
- **AI commit messages (⌥⌘G):** written from the staged diff in your repository's style
- **AI conflict resolution:** a proposal per conflict region with an explanation and confidence;
  you review every file before it is staged. "Resolve All" prepares proposals for every file.
- **Merge & rebase:** start from the branch menu; conflicts show region by region with Continue / Abort
- **Worktrees:** one checkout per agent task from the Worktrees toolbar menu; each opens in its own
  window, and windows merge into tabs
- **Settings (⌘,):** preferred agent, commit-graph maintenance; Repository menu: AI on/off, `.ottoignore`
- **Live refresh:** the UI follows file and ref changes (e.g. an AI agent working in the repo);
  git-ignored files such as build output are skipped

## AI and privacy

Otto runs your installed **Claude Code** (`claude`) or **Codex** (`codex`) CLI headless, so it
uses the account you are already signed in with. No API key, and the app never reads a token.
Requests run in an empty directory and get only what the feature needs: the staged diff, or the
conflict regions with their context. Claude Code runs without tools, so it can't open any file;
Codex runs in its read-only sandbox, which can't change files but may still read them.
Nothing is staged without your approval.

Keeping code away from AI:

```sh
git config otto.ai false      # turn AI off for one repository
```

Files matching `.env*`, `*.pem`, `*.key`, `*.p12`, `id_rsa*`, `id_ed25519*`, `secrets/**`,
`.npmrc`, `.netrc` are never sent. Add your own patterns, one per line, in a `.ottoignore` file
at the repository root. Otto has no telemetry.

## Build from source

A Rust core (gitoxide for reads, the `git` CLI for writes) under a SwiftUI app. Requires Rust (stable)
and Xcode 26+.

```sh
./scripts/build-core.sh        # Rust core → App/OttoCoreFFI.xcframework + Swift bindings
swift run --package-path App   # or: open App/Package.swift
cargo test                     # core tests (macOS, Linux, Windows)
./scripts/package.sh           # build/Otto.app + build/Otto-<version>.dmg
```

Real AI round trips (use your Claude login) are opt-in tests:
`cargo test -p otto-core real_claude -- --ignored --nocapture`

## More

[Contributing](CONTRIBUTING.md) · [Changes](CHANGELOG.md) · [Design](docs/DESIGN.md) (Turkish) ·
[Branches and releases](docs/RELEASING.md) · [Security](SECURITY.md)

## License

[Functional Source License 1.1, Apache 2.0 Future License](LICENSE.md) (FSL-1.1-ALv2).
Free for any use, including at work, except offering a competing product; each release becomes
Apache-2.0 two years after it ships.

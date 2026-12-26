<p align="center">
  <img src="docs/images/icon.png" width="120" alt="Otto: a one-eyed octopus whose arms are branches">
</p>
<h1 align="center">Otto</h1>
<p align="center">A fast, native Git client for the Mac, made for working alongside AI coding agents.</p>
<p align="center"><a href="https://ottogui.app"><b>ottogui.app</b></a></p>
<p align="center"><b>English</b> · <a href="README.tr.md">Türkçe</a></p>

![The history with its commit graph, and below it the changed files, a commit message written by AI and the diff](docs/images/hero.png)

Agents write a lot of code quickly. Otto is where you look at it, keep what is good and take back the rest:

- **Review fast.** Walk every change with ↑ and ↓, file after file; stage hunks or single lines.
- **Undo anything.** Commits, merges, resets, even discarded changes come back with ⌥⌘Z. Take a checkpoint
  before letting an agent loose, then see what changed since, with a summary if you like.
- **Review with AI.** Suggestions appear under the lines they are about. Keep the good ones and open a pull
  request with them, on GitHub, GitLab or wherever your remote is.
- **Stay current.** The window follows the repository while an agent works in it.
- **Use the AI you already have.** Reviews, summaries, commit messages and conflict proposals run through your installed
  `claude` or `codex` and its login. No API key is needed; you can enter one if you prefer. Pick the model and how much it reasons.

### Conflicts in an editor of their own

Both sides are above and the result below, as text you can edit. Take one side, both, or ask your AI for a
proposal, with its reasons and how sure it is. Nothing is staged until you have looked at it.

![The conflicted files at the side, the current and incoming version of one above, and the result below, with a conflict resolved by hand](docs/images/conflict.png)

### Two layouts, light and dark

The history above the files and diff, or in a column beside them.

![The light theme with the history in a column on the left and a commit's diff on the right](docs/images/columns.png)

Everything it does, with the shortcuts, is in the [release notes](CHANGELOG.md).

## Install

With [Homebrew](https://brew.sh), the recommended way: Otto opens on the first launch without a warning.

```sh
brew install --cask ottopuslabs/tap/otto           # latest release
brew install --cask ottopuslabs/tap/otto@beta      # newest build, release candidates included
brew install --cask ottopuslabs/tap/otto@0.1.1     # one specific version
```

Or download `Otto-<version>.dmg` from [Releases](https://github.com/ottopuslabs/otto-gui/releases) and drag
Otto to Applications; see **First launch** below.

Otto looks for a newer release once a day: one request for `https://ottogui.app/releases.json`, with only
`User-Agent: Otto/<version>`. It carries no identifier and nothing about you or your Mac; we count these
requests to know roughly how many people use Otto and which versions. If the site can't be reached, and for
release candidates, it asks GitHub's public release list the same way. Turn it off in Settings ▸ Check for updates automatically.

Every version keeps its own release page and cask, so older versions stay installable.

Requirements: macOS 14 or later, git. AI features need Claude Code or the Codex CLI, signed in.

> **First launch.** Releases are not notarized by Apple yet, so macOS stops the first launch with
> "Apple could not verify “Otto” is free of malware". Homebrew avoids this: the cask clears the
> quarantine flag for you. With the DMG:
>
> 1. Open Otto once and choose **Done** in the warning.
> 2. Open **System Settings → Privacy & Security**, scroll to **Security**, and choose **Open Anyway**
>    next to "“Otto” was blocked". Confirm with your password or Touch ID.
> 3. Open Otto again and choose **Open**. macOS remembers this until you replace the app with a new download.
>
> Or, in Terminal: `xattr -dr com.apple.quarantine /Applications/Otto.app`
>
> Notarization is tracked in [#22](https://github.com/ottopuslabs/otto-gui/issues/22).

## AI and privacy

Otto runs your installed **Claude Code** (`claude`) or **Codex** (`codex`) CLI headless, so it
uses the account you are already signed in with. You can choose the model, how much it reasons, and an API key instead of that account (Settings). A key is kept in the macOS Keychain.
Requests run in an empty directory and get only what the feature needs: the staged diff, the
conflict regions with their context, or the changes to review or summarize. Claude Code runs without tools, so it can't open any file;
Codex runs in its read-only sandbox, which can't change files but may still read them.
Nothing is staged without your approval, and nothing is pushed before you click.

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
cargo test                     # core tests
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

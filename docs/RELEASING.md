# Branching and releases

```
main ──●────────────────────────●  v0.1.0 ──────────●  v0.2.0
        \                      / (merge)            /
         release/0.1.0 ──●──●──●  v0.1.0-rc.N       release/0.2.0 …
                         |  |  ^
       feature/log-graph ┘  |  |
       feature/diff-view ───┘  |
       feature/live-refresh ───┘
```

- **main** holds only shipped releases. Every commit on it is a tagged version.
- **release/X.Y.Z** is the release candidate. It branches from `main`, and features merge into it with `--no-ff`.
- **feature/\<name\>** branches from the current `release/X.Y.Z`. Each feature lands as one merge commit.
- **Release candidates:** tag `vX.Y.Z-rc.N` on the release branch whenever you hand out a test build.
- **Shipping:**
  1. Bump the version in `core/Cargo.toml`.
  2. Merge `release/X.Y.Z` into `main` with `--no-ff`.
  3. Tag `vX.Y.Z`.
  4. Delete the release branch.
- **Fixes after a release:**
  1. Create `release/X.Y.(Z+1)` from tag `vX.Y.Z`.
  2. Apply the same flow.

## Old versions stay installable

- **Tags are never moved or deleted.** Every `vX.Y.Z` stays buildable with `git checkout vX.Y.Z && ./scripts/build-core.sh && swift build -c release --package-path App`.
- **Every tag gets a GitHub Release** with its own notarized `Strand-X.Y.Z.dmg`. The release workflow lands in M4. Release assets are never replaced.
- **Homebrew:** `brew install --cask strand` installs the latest release. An older one is installed from its GitHub Release DMG.

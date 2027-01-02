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

- **main** holds only shipped releases. Every commit on it is a tagged version. GitHub takes changes to it only
  through a pull request with green `core` and `mac` checks, from everyone.
- **release/X.Y.Z** is the release candidate. It branches from `main`, and features merge into it with `--no-ff`.
- **feature/\<name\>** branches from the current `release/X.Y.Z`. Each feature lands as one merge commit.
- **Release candidates:** tag `vX.Y.Z-rc.N` on the release branch whenever you hand out a test build.
- **Shipping:**
  1. Bump the version in `core/Cargo.toml` and rename `Unreleased` in `CHANGELOG.md` to the version.
  2. Open a pull request from `release/X.Y.Z` to `main` and merge it with a merge commit once CI is green.
  3. Tag `vX.Y.Z` on that merge commit and push the tag.
  4. Delete your local release branch. The one on GitHub stays: `release/*` can't be deleted there.
- **Fixes after a release:**
  1. Create `release/X.Y.(Z+1)` from tag `vX.Y.Z`.
  2. Apply the same flow.

## Shipping a version, step by step

```sh
git switch release/0.1.0
git tag v0.1.0-rc.1 && git push origin release/0.1.0 v0.1.0-rc.1   # test build (prerelease)
# …fixes land as feature/fix branches merged into release/0.1.0, more rc tags as needed…
gh pr create --base main --head release/0.1.0 --title "Otto 0.1.0" --body ""
gh pr merge release/0.1.0 --merge                                   # once CI is green
git switch main && git pull --ff-only
git tag v0.1.0 && git push origin v0.1.0                            # the release
git branch -d release/0.1.0
```

Each pushed tag runs `.github/workflows/release.yml`:
1. It checks that the tag matches `core/Cargo.toml`, so bump that first for the next version.
2. It builds the universal DMG.
3. It publishes the DMG and a filled-in `otto.rb` cask on a new GitHub Release, with the
   version's `CHANGELOG.md` section as the release notes (rc tags use the `X.Y.Z` section).

It runs on GitHub's Intel Macs. The Apple silicon ones are about three times as fast but often all taken, and
GitHub gives a run up after 15 minutes without a machine. To use them, set the repository variable
`MAC_RUNNER` to `macos-26` (Settings ▸ Secrets and variables ▸ Actions ▸ Variables); delete it to go back.

The Homebrew tap (`<owner>/homebrew-tap`, sources in [packaging/homebrew-tap](../packaging/homebrew-tap))
picks new releases up within 6 hours; run its `update` workflow from the Actions tab to do it at once.

Signing and notarization need these repository secrets. Without them the DMG is ad-hoc signed,
Gatekeeper blocks it on first launch, and the cask removes the quarantine flag after installing.

| Secret | Value |
|---|---|
| `MACOS_CERT_P12` | base64 of a *Developer ID Application* certificate exported as .p12 |
| `MACOS_CERT_PASSWORD` | the .p12 password |
| `MACOS_SIGN_IDENTITY` | e.g. `Developer ID Application: Your Name (TEAMID)` |
| `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_PASSWORD` | for `notarytool` (app-specific password) |

Locally: `OTTO_SIGN_IDENTITY=… OTTO_NOTARY_PROFILE=… ./scripts/package.sh 0.1.0`.

## Old versions stay installable

- **Tags are never moved or deleted.** Every `vX.Y.Z` stays buildable with
  `git checkout vX.Y.Z && ./scripts/package.sh`.
- **Every tag gets its own GitHub Release** with `Otto-X.Y.Z.dmg`. The workflow only ever creates
  releases, never replaces one.
- **Homebrew:** `otto` follows the latest release and `otto@beta` the newest build; every stable
  release also gets its own `otto@X.Y.Z` cask that is never changed.

# Contributing

**English** · [Türkçe](CONTRIBUTING.tr.md)

Bug reports, ideas and pull requests are welcome. For anything bigger than a small fix, open an
issue first so we can agree on the approach.

## Setup

Otto is a Rust core (gitoxide for reads, the `git` CLI for writes) under a SwiftUI app. You need Rust (stable),
Xcode 26+ and git. The design is described in [docs/DESIGN.md](docs/DESIGN.md) (Turkish).

```sh
./scripts/build-core.sh          # once, and after every change to core/
swift run --package-path App     # or: open App/Package.swift
```

## Branches

Work happens on release branches (see [docs/RELEASING.md](docs/RELEASING.md)):

- Branch from the current `release/X.Y.Z`, as `feature/<name>` or `fix/<name>`.
- Open the pull request against that release branch, not `main`. `main` only holds shipped releases.

## Before opening a pull request

```sh
cargo clippy --all-targets -- -D warnings
cargo test
./scripts/package.sh             # if you touched App/, scripts/ or packaging/; makes the app and the DMG in build/
```

Tests that call a real AI agent, with your own login, are opt-in:
`cargo test -p otto-core real_claude -- --ignored --nocapture`

- **Tests:** new core behaviour comes with a test in `core/tests/`. Tests build throwaway repositories
  with the real `git` CLI. AI tests use a fake agent; never call a real model in default tests.
- **Portability:** `core/` must stay platform independent, though only macOS is built and tested for now.
- **Writes:** every write goes through the `git` CLI and the undo log (`write::mutate`). Anything that
  can lose work takes a checkpoint first.
- **Privacy:** nothing new may reach an AI agent without going through the `ai::guard` path filter.
- **Commits:** one logical change per commit, imperative subject line under 72 characters.
- **Changelog:** add user-visible changes to the `Unreleased` section of [CHANGELOG.md](CHANGELOG.md).

## License

By contributing you agree that your contribution is licensed under the project's
[FSL-1.1-ALv2](LICENSE.md) license.

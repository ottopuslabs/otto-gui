# Strand

Fast, native macOS Git client built for working alongside AI coding agents.
Rust core (gitoxide for reads, `git` CLI for writes) + SwiftUI shell.
AI features (conflict resolution, commit messages) run through your installed
`claude` / `codex` CLI and its existing login — no API keys.

Design: [docs/DESIGN.md](docs/DESIGN.md) · Branching & releases: [docs/RELEASING.md](docs/RELEASING.md)

## Status

M0: open a repository, see branch and staged / unstaged / untracked changes.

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

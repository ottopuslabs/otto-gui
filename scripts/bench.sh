#!/bin/sh
# Times Otto's core on a large repository (git/git at a pinned tag): see docs/benchmarks/.
#   scripts/bench.sh [path-to-clone]     default: ${OTTO_BENCH_DIR:-${TMPDIR:-/tmp}/otto-bench}/git
# The clone (history up to the tag, ~300 MB) is made once and reused.
set -eu
cd "$(dirname "$0")/.."
TAG=v2.49.0
DIR="${1:-${OTTO_BENCH_DIR:-${TMPDIR:-/tmp}/otto-bench}/git}"

if [ ! -d "$DIR/.git" ]; then
  git clone --single-branch --branch "$TAG" https://github.com/git/git "$DIR"
fi
git -C "$DIR" -c advice.detachedHead=false checkout -q --detach "$TAG"

echo "machine: $(sysctl -n machdep.cpu.brand_string), macOS $(sw_vers -productVersion), $(git --version)"
echo "repository: git/git $TAG $(git -C "$DIR" rev-parse HEAD), $(git -C "$DIR" rev-list --all --count) commits"

# Otto writes git's commit-graph when it opens a repository: once without it, once with it.
rm -rf "$DIR/.git/objects/info/commit-graph" "$DIR/.git/objects/info/commit-graphs"
echo "## without a commit-graph"
cargo run -q --release -p otto-core --example bench -- "$DIR"
git -C "$DIR" commit-graph write --reachable --changed-paths --no-progress
echo "## with a commit-graph"
cargo run -q --release -p otto-core --example bench -- "$DIR"

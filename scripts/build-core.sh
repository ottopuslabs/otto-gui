#!/bin/sh
# Rust core → Swift bindings + App/OttoCoreFFI.xcframework (used by App/Package.swift).
#   scripts/build-core.sh [release|debug]
# Universal (arm64 + x86_64) when the Rust targets of both are installed (CI does that for main and releases;
# locally: rustup target add aarch64-apple-darwin x86_64-apple-darwin), host arch otherwise.
set -eu
cd "$(dirname "$0")/.."
PROFILE="${1:-release}"
FLAG=""; [ "$PROFILE" = release ] && FLAG="--release"

HOST=$(rustc -vV | sed -n 's/^host: //p')
# Always with --target, also for one architecture: the output folder, and so CI's cache, stays the same.
if [ "$(rustup target list --installed 2>/dev/null | grep -c -e '^aarch64-apple-darwin$' -e '^x86_64-apple-darwin$')" = 2 ]; then
  cargo build $FLAG -p otto-core --target aarch64-apple-darwin --target x86_64-apple-darwin # side by side
  mkdir -p target/universal/$PROFILE
  lipo -create -output target/universal/$PROFILE/libotto_core.a \
    target/aarch64-apple-darwin/$PROFILE/libotto_core.a target/x86_64-apple-darwin/$PROFILE/libotto_core.a
  STATIC=target/universal/$PROFILE/libotto_core.a
  echo "universal: arm64 + x86_64"
else
  cargo build $FLAG -p otto-core --target "$HOST"
  STATIC=target/$HOST/$PROFILE/libotto_core.a
  echo "host arch only (add the other *-apple-darwin target for a universal build)"
fi

rm -rf build/bindings App/OttoCoreFFI.xcframework
# The build above made uniffi-bindgen too; `cargo run` would compile everything again as a debug build.
"target/$HOST/$PROFILE/uniffi-bindgen" generate "target/$HOST/$PROFILE/libotto_core.dylib" -l swift -o build/bindings

mkdir -p build/headers App/Sources/OttoCore
cp build/bindings/otto_coreFFI.h build/headers/
cp build/bindings/otto_coreFFI.modulemap build/headers/module.modulemap
cp build/bindings/otto_core.swift App/Sources/OttoCore/

xcodebuild -create-xcframework -library "$STATIC" -headers build/headers \
  -output App/OttoCoreFFI.xcframework >/dev/null
echo "ok: App/OttoCoreFFI.xcframework"

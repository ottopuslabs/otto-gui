#!/bin/sh
# Rust core → Swift bindings + App/OttoCoreFFI.xcframework (used by App/Package.swift).
#   scripts/build-core.sh [release|debug]
# Universal (arm64 + x86_64) when the x86_64-apple-darwin Rust target is installed
# (CI installs it; locally: rustup target add x86_64-apple-darwin), host arch otherwise.
set -eu
cd "$(dirname "$0")/.."
PROFILE="${1:-release}"
FLAG=""; [ "$PROFILE" = release ] && FLAG="--release"

if rustup target list --installed 2>/dev/null | grep -q '^x86_64-apple-darwin$'; then
  for t in aarch64-apple-darwin x86_64-apple-darwin; do
    cargo build $FLAG -p otto-core --target "$t"
  done
  mkdir -p target/universal/$PROFILE
  lipo -create -output target/universal/$PROFILE/libotto_core.a \
    target/aarch64-apple-darwin/$PROFILE/libotto_core.a target/x86_64-apple-darwin/$PROFILE/libotto_core.a
  STATIC=target/universal/$PROFILE/libotto_core.a
  DYLIB=target/aarch64-apple-darwin/$PROFILE/libotto_core.dylib
  echo "universal: arm64 + x86_64"
else
  cargo build $FLAG -p otto-core
  STATIC=target/$PROFILE/libotto_core.a
  DYLIB=target/$PROFILE/libotto_core.dylib
  echo "host arch only (add the x86_64-apple-darwin target for a universal build)"
fi

rm -rf build/bindings App/OttoCoreFFI.xcframework
cargo run -q --bin uniffi-bindgen -- generate "$DYLIB" -l swift -o build/bindings

mkdir -p build/headers App/Sources/OttoCore
cp build/bindings/otto_coreFFI.h build/headers/
cp build/bindings/otto_coreFFI.modulemap build/headers/module.modulemap
cp build/bindings/otto_core.swift App/Sources/OttoCore/

xcodebuild -create-xcframework -library "$STATIC" -headers build/headers \
  -output App/OttoCoreFFI.xcframework >/dev/null
echo "ok: App/OttoCoreFFI.xcframework"

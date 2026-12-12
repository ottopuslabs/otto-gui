#!/bin/sh
# Rust core → Swift bindings + StrandCoreFFI.xcframework (used by App/Package.swift).
# ponytail: host arch only (arm64); add x86_64 + lipo when shipping a universal build (M4).
set -eu
cd "$(dirname "$0")/.."
PROFILE="${1:-release}"
FLAG=""; [ "$PROFILE" = release ] && FLAG="--release"

cargo build $FLAG -p strand-core
LIB="target/$PROFILE"

rm -rf build/bindings App/StrandCoreFFI.xcframework
cargo run -q --bin uniffi-bindgen -- generate "$LIB/libstrand_core.dylib" -l swift -o build/bindings

mkdir -p build/headers App/Sources/StrandCore
cp build/bindings/strand_coreFFI.h build/headers/
cp build/bindings/strand_coreFFI.modulemap build/headers/module.modulemap
cp build/bindings/strand_core.swift App/Sources/StrandCore/

xcodebuild -create-xcframework -library "$LIB/libstrand_core.a" -headers build/headers \
  -output App/StrandCoreFFI.xcframework >/dev/null
echo "ok: App/StrandCoreFFI.xcframework"

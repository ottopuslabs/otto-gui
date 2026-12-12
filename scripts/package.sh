#!/bin/sh
# Builds build/Strand.app and build/Strand-<version>.dmg.
#   scripts/package.sh [version]          (default: version in core/Cargo.toml)
# Optional environment:
#   STRAND_SIGN_IDENTITY   "Developer ID Application: …" → hardened-runtime signature (else ad-hoc)
#   STRAND_NOTARY_PROFILE  notarytool keychain profile → notarize and staple the DMG
set -eu
cd "$(dirname "$0")/.."
VERSION="${1:-$(sed -n 's/^version = "\(.*\)"/\1/p' core/Cargo.toml | head -1)}"
APP=build/Strand.app
DMG=build/Strand-$VERSION.dmg

./scripts/build-core.sh release
if lipo -info App/StrandCoreFFI.xcframework/*/libstrand_core.a 2>/dev/null | grep -q x86_64; then
  swift build -c release --package-path App --arch arm64 --arch x86_64
  BIN=App/.build/apple/Products/Release/Strand
else
  swift build -c release --package-path App
  BIN=App/.build/release/Strand
fi

rm -rf "$APP" "$DMG" build/dmg
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Strand"
[ -f packaging/AppIcon.icns ] && cp packaging/AppIcon.icns "$APP/Contents/Resources/"
sed "s/{{VERSION}}/$VERSION/g" packaging/Info.plist > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

if [ -n "${STRAND_SIGN_IDENTITY:-}" ]; then
  codesign --force --options runtime --timestamp --sign "$STRAND_SIGN_IDENTITY" "$APP"
else
  codesign --force --sign - "$APP"   # ad-hoc: runs locally, Gatekeeper will warn elsewhere
fi
codesign --verify --strict "$APP"

mkdir -p build/dmg
cp -R "$APP" build/dmg/
ln -s /Applications build/dmg/Applications
hdiutil create -quiet -volname "Strand $VERSION" -srcfolder build/dmg -ov -format UDZO "$DMG"
rm -rf build/dmg
[ -n "${STRAND_SIGN_IDENTITY:-}" ] && codesign --sign "$STRAND_SIGN_IDENTITY" --timestamp "$DMG"

if [ -n "${STRAND_NOTARY_PROFILE:-}" ]; then
  xcrun notarytool submit "$DMG" --keychain-profile "$STRAND_NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG"
fi

echo "ok: $DMG"
echo "sha256: $(shasum -a 256 "$DMG" | cut -d' ' -f1)"

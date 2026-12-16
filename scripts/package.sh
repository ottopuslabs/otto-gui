#!/bin/sh
# Builds build/Octo.app and build/Octo-<version>.dmg.
#   scripts/package.sh [version]          (default: version in core/Cargo.toml)
# Optional environment:
#   OCTO_SIGN_IDENTITY   "Developer ID Application: …" → hardened-runtime signature (else ad-hoc)
#   OCTO_NOTARY_PROFILE  notarytool keychain profile → notarize and staple the DMG
set -eu
cd "$(dirname "$0")/.."
VERSION="${1:-$(sed -n 's/^version = "\(.*\)"/\1/p' core/Cargo.toml | head -1)}"
APP=build/Octo.app
DMG=build/Octo-$VERSION.dmg

./scripts/build-core.sh release
# SwiftPM stamps the binary with the deployment target as its SDK, and macOS then shows it in the
# look of that old release (small window buttons, no glass toolbar). Stamp the SDK really used.
STAMP="-Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker $(xcrun --sdk macosx --show-sdk-version)"
if lipo -info App/OctoCoreFFI.xcframework/*/libocto_core.a 2>/dev/null | grep -q x86_64; then
  swift build -c release --package-path App --arch arm64 --arch x86_64 $STAMP
  BIN=App/.build/apple/Products/Release/Octo
else
  swift build -c release --package-path App $STAMP
  BIN=App/.build/release/Octo
fi

rm -rf "$APP" "$DMG" build/dmg
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Octo"
[ -f packaging/AppIcon.icns ] && cp packaging/AppIcon.icns "$APP/Contents/Resources/"
# The accent colour: grey selections. (macOS's own graphite accent would grey the window buttons too.)
xcrun actool packaging/Assets.xcassets --compile "$APP/Contents/Resources" --platform macosx \
  --minimum-deployment-target 14.0 --errors --warnings >/dev/null
sed "s/{{VERSION}}/$VERSION/g" packaging/Info.plist > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

if [ -n "${OCTO_SIGN_IDENTITY:-}" ]; then
  codesign --force --options runtime --timestamp --sign "$OCTO_SIGN_IDENTITY" "$APP"
else
  codesign --force --sign - "$APP"   # ad-hoc: runs locally, Gatekeeper will warn elsewhere
fi
codesign --verify --strict "$APP"

mkdir -p build/dmg
cp -R "$APP" build/dmg/
ln -s /Applications build/dmg/Applications
hdiutil create -quiet -volname "Octo $VERSION" -srcfolder build/dmg -ov -format UDZO "$DMG"
rm -rf build/dmg
[ -n "${OCTO_SIGN_IDENTITY:-}" ] && codesign --sign "$OCTO_SIGN_IDENTITY" --timestamp "$DMG"

if [ -n "${OCTO_NOTARY_PROFILE:-}" ]; then
  xcrun notarytool submit "$DMG" --keychain-profile "$OCTO_NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG"
fi

echo "ok: $DMG"
echo "sha256: $(shasum -a 256 "$DMG" | cut -d' ' -f1)"

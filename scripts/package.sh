#!/bin/sh
# Builds build/Otto.app and build/Otto-<version>.dmg.
#   scripts/package.sh [version]          (default: version in core/Cargo.toml)
# Optional environment:
#   OTTO_SIGN_IDENTITY   "Developer ID Application: …" → hardened-runtime signature (else ad-hoc)
#   OTTO_NOTARY_PROFILE  notarytool keychain profile → notarize and staple the DMG
set -eu
cd "$(dirname "$0")/.."
VERSION="${1:-$(sed -n 's/^version = "\(.*\)"/\1/p' core/Cargo.toml | head -1)}"
APP=build/Otto.app
DMG=build/Otto-$VERSION.dmg

./scripts/build-core.sh release
# SwiftPM stamps the binary with the deployment target as its SDK, and macOS then shows it in the
# look of that old release (small window buttons, no glass toolbar). Stamp the SDK really used.
STAMP="-Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker $(xcrun --sdk macosx --show-sdk-version)"
ARCHS=$(uname -m)
lipo -info App/OttoCoreFFI.xcframework/*/libotto_core.a | grep -q x86_64 && ARCHS="arm64 x86_64"
# One architecture at a time: given both, SwiftPM switches to another build system, which doesn't
# find the Rust library.
BINS=""
for arch in $ARCHS; do
  swift build -c release --package-path App --arch "$arch" $STAMP
  cp "$(swift build -c release --package-path App --arch "$arch" --show-bin-path)/Otto" "build/Otto-$arch"
  BINS="$BINS build/Otto-$arch"
done

rm -rf "$APP" "$DMG" build/dmg
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create -output "$APP/Contents/MacOS/Otto" $BINS
rm $BINS
[ -f packaging/AppIcon.icns ] && cp packaging/AppIcon.icns "$APP/Contents/Resources/"
# The accent colour: grey selections. (macOS's own graphite accent would grey the window buttons too.)
xcrun actool packaging/Assets.xcassets --compile "$APP/Contents/Resources" --platform macosx \
  --minimum-deployment-target 14.0 --errors --warnings >/dev/null
# Strings: SwiftUI and String(localized:) look in Bundle.main, so the compiled catalog goes straight into
# Resources (en.lproj, tr.lproj). SwiftPM's own copy (Otto_Otto.bundle) is not shipped.
xcrun xcstringstool compile App/Sources/Otto/Localizable.xcstrings -o "$APP/Contents/Resources"
for lang in $(plutil -extract CFBundleLocalizations xml1 -o - packaging/Info.plist | sed -n 's|.*<string>\(.*\)</string>.*|\1|p'); do
  [ -f "$APP/Contents/Resources/$lang.lproj/Localizable.strings" ] || { echo "missing $lang.lproj in the app" >&2; exit 1; }
done
sed "s/{{VERSION}}/$VERSION/g" packaging/Info.plist > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

if [ -n "${OTTO_SIGN_IDENTITY:-}" ]; then
  codesign --force --options runtime --timestamp --sign "$OTTO_SIGN_IDENTITY" "$APP"
else
  codesign --force --sign - "$APP"   # ad-hoc: runs locally, Gatekeeper will warn elsewhere
fi
codesign --verify --strict "$APP"

mkdir -p build/dmg
cp -R "$APP" build/dmg/
ln -s /Applications build/dmg/Applications
hdiutil create -quiet -volname "Otto $VERSION" -srcfolder build/dmg -ov -format UDZO "$DMG"
rm -rf build/dmg
[ -n "${OTTO_SIGN_IDENTITY:-}" ] && codesign --sign "$OTTO_SIGN_IDENTITY" --timestamp "$DMG"

if [ -n "${OTTO_NOTARY_PROFILE:-}" ]; then
  xcrun notarytool submit "$DMG" --keychain-profile "$OTTO_NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG"
fi

echo "ok: $DMG"
echo "sha256: $(shasum -a 256 "$DMG" | cut -d' ' -f1)"

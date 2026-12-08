#!/usr/bin/env bash
# Builds a Diskwise release into dist/:
#   Diskwise-<v>.dmg, diskwise-<v>-arm64.zip (CLI), appcast.xml (Sparkle), rules.json + .sig (feed),
#   diskwise.rb (Homebrew cask), SHA256SUMS.
#
# Signed + notarized when available (needed for other people's Macs):
#   DEVELOPER_ID    "Developer ID Application: Name (TEAMID)" (auto-detected from the keychain if unset)
#   NOTARY_PROFILE  keychain profile from: xcrun notarytool store-credentials diskwise-notary --apple-id … --team-id …
# Also needed: the Sparkle EdDSA key in the login keychain (generate_keys) and the rules key at
#   ~/.config/diskwise/rules-signing.key (swift scripts/rules-sign.swift keygen …).
# Without a Developer ID it builds an ad-hoc signed DMG that only opens on this Mac.
#
# Usage: scripts/release.sh [version]
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-$(grep -m1 'MARKETING_VERSION' project.yml | sed -E 's/.*"(.*)"/\1/')}"
BUILD_NUMBER="${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
BUNDLE_ID="${BUNDLE_ID:-app.diskwise.Diskwise}"
NOTARY_PROFILE="${NOTARY_PROFILE:-diskwise-notary}"
RULES_KEY="${RULES_KEY:-$HOME/.config/diskwise/rules-signing.key}"
REPO="${REPO:-r3ddyarun/diskwise}"
DIST="dist"
BUILD="build/release"
APP="$BUILD/Build/Products/Release/Diskwise.app"

if [[ -z "${DEVELOPER_ID:-}" ]]; then
  DEVELOPER_ID="$(security find-identity -v -p codesigning | sed -nE 's/.*"(Developer ID Application: [^"]+)".*/\1/p' | head -1 || true)"
fi
TEAM_ID="$(sed -nE 's/.*\(([A-Z0-9]{10})\)$/\1/p' <<<"${DEVELOPER_ID:-}")"

echo "==> Diskwise $VERSION ($BUILD_NUMBER)"
[[ -n "${DEVELOPER_ID:-}" ]] && echo "    signing as: $DEVELOPER_ID" || echo "    no Developer ID found: ad-hoc signing (local use only)"

echo "==> Tests"
swift test 2>&1 | tail -1

echo "==> Generate project"
BUNDLE_ID="$BUNDLE_ID" DEVELOPMENT_TEAM="$TEAM_ID" DISKWISE_STATS_URL="${DISKWISE_STATS_URL:-}" xcodegen generate -q

echo "==> Build app (Release, arm64)"
rm -rf "$BUILD" "$DIST"; mkdir -p "$DIST"
SIGN_ARGS=(CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO)
if [[ -n "${DEVELOPER_ID:-}" ]]; then
  # Let Xcode sign the app and Sparkle's nested helpers in the right order.
  SIGN_ARGS=(CODE_SIGN_IDENTITY="$DEVELOPER_ID" DEVELOPMENT_TEAM="$TEAM_ID" OTHER_CODE_SIGN_FLAGS="--timestamp")
fi
xcodebuild -project Diskwise.xcodeproj -scheme Diskwise -configuration Release \
  -derivedDataPath "$BUILD" -destination 'platform=macOS,arch=arm64' \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" "${SIGN_ARGS[@]}" build -quiet
codesign --verify --deep --strict "$APP"

echo "==> Build CLI"
swift build -c release --product diskwise -q
cp .build/release/diskwise "$DIST/diskwise"
cp -R .build/release/Diskwise_DiskwiseCore.bundle "$DIST/" 2>/dev/null || true
if [[ -n "${DEVELOPER_ID:-}" ]]; then
  codesign --force --timestamp --options runtime --sign "$DEVELOPER_ID" "$DIST/diskwise"
else
  codesign --force --sign - "$DIST/diskwise"
fi

notarize() { # path
  [[ -z "${DEVELOPER_ID:-}" ]] && return 0
  if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
    echo "    !! notary profile '$NOTARY_PROFILE' not found; skipping notarization"
    return 0
  fi
  echo "==> Notarize $(basename "$1")"
  xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait
}

ditto -c -k --keepParent "$APP" "$BUILD/Diskwise.zip"
notarize "$BUILD/Diskwise.zip" && { [[ -n "${DEVELOPER_ID:-}" ]] && xcrun stapler staple "$APP" 2>/dev/null || true; }

echo "==> DMG"
STAGE="$BUILD/dmg"; rm -rf "$STAGE"; mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
DMG="$DIST/Diskwise-$VERSION.dmg"
hdiutil create -quiet -volname "Diskwise $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
if [[ -n "${DEVELOPER_ID:-}" ]]; then
  codesign --force --timestamp --sign "$DEVELOPER_ID" "$DMG"
  notarize "$DMG" && xcrun stapler staple "$DMG" 2>/dev/null || true
fi

echo "==> CLI zip"
(cd "$DIST" && ditto -c -k --sequesterRsrc diskwise Diskwise_DiskwiseCore.bundle "diskwise-$VERSION-arm64.zip" 2>/dev/null \
  || ditto -c -k diskwise "diskwise-$VERSION-arm64.zip") && rm -rf "$DIST/diskwise" "$DIST/Diskwise_DiskwiseCore.bundle"

echo "==> Rules feed"
cp Sources/DiskwiseCore/Resources/rules.json "$DIST/rules.json"
if [[ -f "$RULES_KEY" ]]; then swift scripts/rules-sign.swift sign "$RULES_KEY" "$DIST/rules.json"
else echo "    !! no rules key at $RULES_KEY; feed left unsigned (apps will ignore it)"; fi

echo "==> Sparkle appcast"
SPARKLE_BIN="$(dirname "$(find "$BUILD/SourcePackages" -name generate_appcast -type f | head -1)")"
if [[ -x "$SPARKLE_BIN/generate_appcast" ]]; then
  APPCAST_DIR="$BUILD/appcast"; mkdir -p "$APPCAST_DIR"; cp "$DMG" "$APPCAST_DIR/"
  "$SPARKLE_BIN/generate_appcast" --download-url-prefix "https://github.com/$REPO/releases/download/v$VERSION/" "$APPCAST_DIR" \
    && cp "$APPCAST_DIR/appcast.xml" "$DIST/appcast.xml" || echo "    !! generate_appcast failed (is the Sparkle key in the keychain?)"
fi

echo "==> Homebrew cask"
SHA="$(shasum -a 256 "$DMG" | cut -d' ' -f1)"
sed -e "s/__VERSION__/$VERSION/" -e "s/__SHA256__/$SHA/" packaging/diskwise.rb.template > "$DIST/diskwise.rb"

(cd "$DIST" && shasum -a 256 ./* > SHA256SUMS)
echo "==> Gatekeeper check"
spctl --assess --type execute --verbose=2 "$APP" 2>&1 | sed 's/^/    /' || true
echo "==> Done:"; ls -lh "$DIST"
echo "Publish with: gh release create v$VERSION $DIST/* --repo $REPO --title \"Diskwise $VERSION\""

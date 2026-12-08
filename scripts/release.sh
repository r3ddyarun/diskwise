#!/usr/bin/env bash
# Builds a distributable MacDisk.dmg (and a zipped CLI).
#
# Signed + notarized when these are available (required for other people's Macs to open it):
#   DEVELOPER_ID   "Developer ID Application: Your Name (TEAMID)"  (auto-detected from the keychain if unset)
#   NOTARY_PROFILE keychain profile made once with:
#                  xcrun notarytool store-credentials macdisk-notary --apple-id you@example.com --team-id TEAMID
# Without them it builds an ad-hoc signed DMG that only opens on this Mac (or after right-click > Open).
#
# Usage: scripts/release.sh [version]
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-$(grep -m1 'MARKETING_VERSION' project.yml | sed -E 's/.*"(.*)"/\1/')}"
BUILD_NUMBER="${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
BUNDLE_ID="${BUNDLE_ID:-app.macdisk.MacDisk}"
NOTARY_PROFILE="${NOTARY_PROFILE:-macdisk-notary}"
DIST="dist"
BUILD="build/release"
APP="$BUILD/Build/Products/Release/MacDisk.app"

if [[ -z "${DEVELOPER_ID:-}" ]]; then
  DEVELOPER_ID="$(security find-identity -v -p codesigning | sed -nE 's/.*"(Developer ID Application: [^"]+)".*/\1/p' | head -1 || true)"
fi
TEAM_ID="$(sed -nE 's/.*\(([A-Z0-9]{10})\)$/\1/p' <<<"${DEVELOPER_ID:-}")"

echo "==> MacDisk $VERSION ($BUILD_NUMBER), bundle $BUNDLE_ID"
[[ -n "${DEVELOPER_ID:-}" ]] && echo "    signing as: $DEVELOPER_ID" || echo "    no Developer ID found: ad-hoc signing (local use only)"

echo "==> Tests"
swift test 2>&1 | tail -1

echo "==> Generate project"
BUNDLE_ID="$BUNDLE_ID" DEVELOPMENT_TEAM="$TEAM_ID" xcodegen generate -q

echo "==> Build app (Release, universal off: Apple silicon only)"
rm -rf "$BUILD" "$DIST"; mkdir -p "$DIST"
xcodebuild -project MacDisk.xcodeproj -scheme MacDisk -configuration Release \
  -derivedDataPath "$BUILD" -destination 'platform=macOS,arch=arm64' \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO build -quiet

echo "==> Build CLI"
swift build -c release --product macdisk -q
cp .build/release/macdisk "$DIST/macdisk"

sign() { # path
  if [[ -n "${DEVELOPER_ID:-}" ]]; then
    codesign --force --timestamp --options runtime --entitlements App/MacDisk.entitlements --sign "$DEVELOPER_ID" "$1"
  else
    codesign --force --options runtime --sign - "$1"
  fi
}

echo "==> Sign"
sign "$APP"
codesign --verify --deep --strict --verbose=1 "$APP"
if [[ -n "${DEVELOPER_ID:-}" ]]; then
  codesign --force --timestamp --options runtime --sign "$DEVELOPER_ID" "$DIST/macdisk"
else
  codesign --force --sign - "$DIST/macdisk"
fi

notarize() { # path
  [[ -z "${DEVELOPER_ID:-}" ]] && return 0
  if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
    echo "    !! notary profile '$NOTARY_PROFILE' not found; skipping notarization (see header of this script)"
    return 0
  fi
  echo "==> Notarize $(basename "$1")"
  xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$1" 2>/dev/null || true
}

echo "==> Notarize app"
ditto -c -k --keepParent "$APP" "$BUILD/MacDisk.zip"
notarize "$BUILD/MacDisk.zip"
[[ -n "${DEVELOPER_ID:-}" ]] && xcrun stapler staple "$APP" 2>/dev/null || true

echo "==> DMG"
STAGE="$BUILD/dmg"; rm -rf "$STAGE"; mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
DMG="$DIST/MacDisk-$VERSION.dmg"
hdiutil create -quiet -volname "MacDisk $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
[[ -n "${DEVELOPER_ID:-}" ]] && codesign --force --timestamp --sign "$DEVELOPER_ID" "$DMG"
notarize "$DMG"

echo "==> CLI zip"
ditto -c -k "$DIST/macdisk" "$DIST/macdisk-$VERSION-arm64.zip" && rm "$DIST/macdisk"

(cd "$DIST" && shasum -a 256 ./* > SHA256SUMS)
echo "==> Gatekeeper check"
spctl --assess --type execute --verbose=2 "$APP" 2>&1 | sed 's/^/    /' || true
echo "==> Done:"; ls -lh "$DIST"

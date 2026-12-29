#!/usr/bin/env bash
# Builds what a GitHub release needs, for the version in apple/project.yml:
#   target/release-artifacts/Solitude-<version>.dmg  universal app
#   target/release-artifacts/appcast.xml             the update feed, signed for Sparkle
# It publishes nothing: .github/workflows/release.yml runs it and drafts the release.
#
# Usage: scripts/release.sh
#   CODESIGN_IDENTITY    "Developer ID Application: …"; default: ad hoc, which
#                        Gatekeeper blocks until the user chooses Open Anyway
#   NOTARY_PROFILE       a `notarytool store-credentials` profile; required with
#                        CODESIGN_IDENTITY
#   SPARKLE_PRIVATE_KEY  signs the update; default: the key in your login keychain
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_URL=https://github.com/Conr86/solitude
IDENTITY="${CODESIGN_IDENTITY:--}"
BUILD="$ROOT/target/xcode-dist"
OUT="$ROOT/target/release-artifacts"

command -v xcodegen >/dev/null || { echo "error: xcodegen not found; brew install xcodegen" >&2; exit 1; }
if [[ $IDENTITY != - && -z "${NOTARY_PROFILE:-}" ]]; then
  echo "error: set NOTARY_PROFILE too, or macOS will block the app" >&2
  exit 1
fi
version="$(sed -n 's/^ *MARKETING_VERSION: *"\(.*\)"/\1/p' "$ROOT/apple/project.yml")"
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "error: MARKETING_VERSION isn't x.y.z: $version" >&2; exit 1; }

echo "==> Building Solitude $version"
cd "$ROOT/apple"
xcodegen --quiet
xcodebuild -project Solitude.xcodeproj -scheme Solitude -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath "$BUILD" -quiet \
  ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO build

rm -rf "$OUT"
mkdir -p "$OUT"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
app="$stage/Solitude.app"
ditto "$BUILD/Build/Products/Release/Solitude.app" "$app"
archs=" $(lipo -archs "$app/Contents/MacOS/Solitude") "
[[ $archs == *" arm64 "* && $archs == *" x86_64 "* ]] || { echo "error: not universal:$archs" >&2; exit 1; }

echo "==> Signing ($IDENTITY)"
sign=(codesign --force --sign "$IDENTITY")
[[ $IDENTITY == - ]] || sign+=(--options runtime --timestamp)
# Inside out. Xcode signs the framework but not the helpers inside it.
sparkle="$app/Contents/Frameworks/Sparkle.framework"
"${sign[@]}" "$sparkle/Versions/B/XPCServices/Installer.xpc"
"${sign[@]}" --preserve-metadata=entitlements "$sparkle/Versions/B/XPCServices/Downloader.xpc"
"${sign[@]}" "$sparkle/Versions/B/Autoupdate"
"${sign[@]}" "$sparkle/Versions/B/Updater.app"
"${sign[@]}" "$sparkle"
"${sign[@]}" "$app"
codesign --verify --deep --strict "$app"

echo "==> Making the disk image"
ln -s /Applications "$stage/Applications"
dmg="$OUT/Solitude-$version.dmg"
hdiutil create -quiet -volname Solitude -srcfolder "$stage" -format UDZO "$dmg"
if [[ $IDENTITY != - ]]; then
  codesign --sign "$IDENTITY" --timestamp "$dmg"
  xcrun notarytool submit "$dmg" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$dmg" # fails if Apple didn't accept it
fi

echo "==> Making the update feed"
appcast=("$BUILD/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast"
  --download-url-prefix "$REPO_URL/releases/download/v$version/"
  --link "$REPO_URL/releases")
if [[ -n "${SPARKLE_PRIVATE_KEY:-}" ]]; then
  printf '%s' "$SPARKLE_PRIVATE_KEY" | "${appcast[@]}" --ed-key-file - "$OUT"
else
  "${appcast[@]}" --account au.conr.solitude "$OUT"
fi
# Installed copies refuse an unsigned update, so don't release one.
grep -q 'sparkle:edSignature=' "$OUT/appcast.xml" || { echo "error: the update isn't signed" >&2; exit 1; }

echo "Built $dmg"

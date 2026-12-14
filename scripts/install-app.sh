#!/usr/bin/env bash
# Builds Solitude for release and installs it in /Applications. Run it again
# to update. Your writing isn't touched: it lives in
# ~/Library/Application Support/Solitude, not in the app.
#
# Usage: scripts/install-app.sh [destination folder, default /Applications]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="${1:-/Applications}"
BUILD="$ROOT/target/xcode-release"

command -v xcodegen >/dev/null || { echo "error: xcodegen not found; brew install xcodegen" >&2; exit 1; }

if pgrep -xq Solitude; then
  echo "error: Solitude is running. Quit it first, so it saves and backs up." >&2
  exit 1
fi

cd "$ROOT/apple"
xcodegen --quiet
# Release: the Rust core is built optimised (see build-core.sh), for this Mac.
xcodebuild -project Solitude.xcodeproj -scheme Solitude -configuration Release \
  -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$BUILD" -quiet build

APP="$BUILD/Build/Products/Release/Solitude.app"
rm -rf "$DEST/Solitude.app"
ditto "$APP" "$DEST/Solitude.app"
echo "Installed $DEST/Solitude.app"

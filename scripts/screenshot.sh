#!/usr/bin/env bash
# Takes the README screenshot: a separate copy of Solitude, on a fresh store of
# sample writing (core/examples/sample_store.rs), with "The Drowned Bell" open
# at its second chapter. Your writing and the installed app aren't touched:
# the copy has its own bundle ID (so its own preferences) and its own store.
#
# Usage: scripts/screenshot.sh [--dark] [--open] [output.png]
#   --dark   dark theme instead of light
#   --open   leave the sample app running to try things, instead of capturing
#   output   default .github/images/screenshot.png
#
# The first run asks for Accessibility and Screen Recording permission for
# your terminal: the window is sized and the caret placed through Accessibility.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:/usr/local/opt/rustup/bin:$PATH"

THEME=light OPEN=0 OUT="$ROOT/.github/images/screenshot.png"
for arg in "$@"; do
  case $arg in
    --dark) THEME=dark ;;
    --open) OPEN=1 ;;
    -*) echo "error: unknown option $arg" >&2; exit 2 ;;
    *) OUT="$arg" ;;
  esac
done

BUNDLE=app.solitude.sample
WORK="$ROOT/target/sample"
BUILD="$ROOT/target/xcode-sample"
STORE="$WORK/solitude.db"
AX="$WORK/ax"

command -v xcodegen >/dev/null || { echo "error: xcodegen not found; brew install xcodegen" >&2; exit 1; }

# A copy left running by --open would hold the old store open.
pkill -f "$BUILD/Build/Products/Debug/Solitude.app/Contents/MacOS/Solitude" || true

echo "==> sample store"
rm -rf "$WORK"
mkdir -p "$WORK"
IDS="$(cargo run -q -p solitude-core --example sample_store -- "$STORE")"
id() { sed -n "s/^$1=//p" <<<"$IDS"; }

echo "==> app (bundle ID $BUNDLE)"
(cd "$ROOT/apple" && xcodegen --quiet && xcodebuild -project Solitude.xcodeproj -scheme Solitude \
  -configuration Debug -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$BUILD" \
  PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE" -quiet build)
swiftc -O "$ROOT/scripts/screenshot-ax.swift" -o "$AX" 2>/dev/null

defaults delete "$BUNDLE" 2>/dev/null || true
defaults write "$BUNDLE" theme "$THEME"
defaults write "$BUNDLE" openProject "$(id project)"
defaults write "$BUNDLE" selectedNode "$(id chapter)"
defaults write "$BUNDLE" expandedNodes -array "$(id project)" "$(id world)" "$(id places)"
defaults write "$BUNDLE" sessionGoal -int 1000
defaults write "$BUNDLE" debugBackupFolder "$WORK/Backups"
defaults write "$BUNDLE" SUEnableAutomaticChecks -bool false
defaults write "$BUNDLE" SUHasLaunchedBefore -bool true

echo "==> launch"
SOLITUDE_STORE="$STORE" "$BUILD/Build/Products/Debug/Solitude.app/Contents/MacOS/Solitude" \
  >"$WORK/app.log" 2>&1 &
PID=$!
disown $PID # its exit is expected; no "Terminated" from the shell

if [[ $OPEN == 1 ]]; then
  echo "Sample app running as PID $PID, on $STORE. Quit it when you're done."
  exit 0
fi
trap 'kill $PID 2>/dev/null || true; defaults delete "$BUNDLE" 2>/dev/null || true' EXIT

WINDOW=
for _ in $(seq 40); do
  WINDOW="$("$AX" $PID prep 1280 820 2>/dev/null | head -1)" && [[ $WINDOW =~ ^[0-9]+$ ]] && break
  WINDOW=
  sleep 0.5
done
[[ -n $WINDOW ]] || { echo "error: the app's window never appeared; see $WORK/app.log" >&2; exit 1; }

"$AX" $PID caret "$(id caret)"
sleep 1 # the caret move restyles and may scroll
WINDOW="$("$AX" $PID prep 1280 820 | head -1)"

echo "==> capture"
mkdir -p "$(dirname "$OUT")"
screencapture -l "$WINDOW" -o "$OUT"
echo "Saved $OUT"

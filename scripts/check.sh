#!/usr/bin/env bash
# Runs every check CI runs. Run it before committing.
#
# Usage: scripts/check.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
export PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:/usr/local/opt/rustup/bin:$PATH"

step() { printf '\n==> %s\n' "$*"; }

step "rustfmt"
cargo fmt --all --check

step "clippy"
cargo clippy --workspace --all-targets -- -D warnings

step "cargo test"
cargo test --workspace

step "third-party notices"
missing="$(cargo tree --locked -p solitude-core -e normal --prefix none --target aarch64-apple-darwin --target x86_64-apple-darwin |
  sed -nE 's/^([^ ]+) v([^ ]+).*/  \1 \2/p' | grep -v '^  solitude-core ' | sort -u |
  grep -vxFf apple/Solitude/THIRD-PARTY-NOTICES.txt || true)"
[[ -z $missing ]] || { printf 'error: run scripts/notices.sh; missing:\n%s\n' "$missing" >&2; exit 1; }

step "build core for Swift"
scripts/build-core.sh

step "swift test: SolitudeCore (bridge)"
(cd apple/SolitudeCore && swift test)

step "swift test: EditorKit"
(cd apple/EditorKit && swift test)

step "xcodebuild test: app (editor on Loro-backed documents)"
command -v xcodegen >/dev/null || { echo "error: xcodegen not found; brew install xcodegen" >&2; exit 1; }
(cd apple && xcodegen --quiet && xcodebuild -project Solitude.xcodeproj -scheme Solitude \
  -destination 'platform=macOS' -quiet test)

printf '\nAll checks passed.\n'

#!/usr/bin/env bash
# Writes apple/Solitude/THIRD-PARTY-NOTICES.txt, the licences of everything the
# app contains. Run it after changing a dependency; scripts/check.sh notices
# if a Rust one is missing.
#
# Usage: scripts/notices.sh      (needs cargo-about: brew install cargo-about)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT/apple/Solitude/THIRD-PARTY-NOTICES.txt"
export PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:/usr/local/opt/rustup/bin:$PATH"
command -v cargo-about >/dev/null || { echo "error: cargo-about not found; brew install cargo-about" >&2; exit 1; }

sparkle="$(sed -n 's/^ *exactVersion: *//p' "$ROOT/apple/project.yml")"
rule="================================================================================"
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
{
  printf 'Solitude includes the following third-party software.\n\n'
  printf '%s\nSparkle %s\n\n' "$rule" "$sparkle"
  curl -fsSL "https://raw.githubusercontent.com/sparkle-project/Sparkle/$sparkle/LICENSE"
  printf '\n%s\nLibre Baskerville\n\n' "$rule"
  cat "$ROOT/apple/EditorKit/Sources/EditorKit/Fonts/OFL.txt"
  printf '\n'
  cargo about generate --locked --fail -c "$ROOT/scripts/notices/about.toml" \
    --manifest-path "$ROOT/core/Cargo.toml" "$ROOT/scripts/notices/about.hbs"
} >"$tmp"
cp "$tmp" "$OUT"
echo "Wrote ${OUT#"$ROOT"/}"

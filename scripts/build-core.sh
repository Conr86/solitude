#!/usr/bin/env bash
# Builds the Rust core and packages it for Swift:
#   apple/SolitudeCore/SolitudeCoreFFI.xcframework        static library + C header
#   apple/SolitudeCore/Sources/SolitudeCore/SolitudeCore.swift  generated bindings
#
# Usage: scripts/build-core.sh [--release] [--universal]
#   --release    optimised build (default: debug)
#   --universal  arm64 + x86_64 (default: this Mac's architecture)
#
# From an Xcode "Run Script" build phase, call it with no flags: it reads
# CONFIGURATION and ARCHS from Xcode's environment instead.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PKG="$ROOT/apple/SolitudeCore"
LIB=solitude_core
FFI_MODULE=SolitudeCoreFFI

# Xcode run scripts get a minimal PATH, so look in the usual rustup locations.
export PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:/usr/local/opt/rustup/bin:$PATH"
command -v cargo >/dev/null || { echo "error: cargo not found; install Rust with rustup" >&2; exit 1; }

profile=debug
archs=()
case "${CONFIGURATION:-}" in Release) profile=release ;; esac
if [[ -n "${ARCHS:-}" ]]; then read -ra archs <<<"$ARCHS"; fi
for arg in "$@"; do
  case "$arg" in
    --release) profile=release ;;
    --universal) archs=(arm64 x86_64) ;;
    *) echo "error: unknown option $arg" >&2; exit 2 ;;
  esac
done
[[ ${#archs[@]} -gt 0 ]] || archs=("$(uname -m)")

cargo_flags=(-p solitude-core)
[[ $profile == release ]] && cargo_flags+=(--release)

# Xcode exports SDK and deployment variables that confuse cargo's host builds.
unset SDKROOT MACOSX_DEPLOYMENT_TARGET
export MACOSX_DEPLOYMENT_TARGET=14.0

libs=()
for arch in "${archs[@]}"; do
  case "$arch" in
    arm64) triple=aarch64-apple-darwin ;;
    x86_64) triple=x86_64-apple-darwin ;;
    *) echo "error: unsupported architecture $arch" >&2; exit 2 ;;
  esac
  rustup target list --installed | grep -qx "$triple" || rustup target add "$triple"
  cargo build "${cargo_flags[@]}" --target "$triple" --manifest-path "$ROOT/Cargo.toml"
  libs+=("$ROOT/target/$triple/$profile/lib$LIB.a")
done

WORK="$ROOT/target/swift"
rm -rf "$WORK" && mkdir -p "$WORK/bindings" "$WORK/headers/$FFI_MODULE"

# Generate bindings from the compiled library's metadata (it is the same for every arch).
dylib="$(dirname "${libs[0]}")/lib$LIB.dylib"
cargo run -q -p uniffi-bindgen --manifest-path "$ROOT/Cargo.toml" -- \
  generate --library "$dylib" --language swift --out-dir "$WORK/bindings"

# Headers live in a subfolder so the module map can't collide with another xcframework's.
cp "$WORK/bindings/$FFI_MODULE.h" "$WORK/headers/$FFI_MODULE/"
cp "$WORK/bindings/$FFI_MODULE.modulemap" "$WORK/headers/$FFI_MODULE/module.modulemap"

if [[ ${#libs[@]} -gt 1 ]]; then
  lipo -create "${libs[@]}" -output "$WORK/lib$LIB.a"
else
  cp "${libs[0]}" "$WORK/lib$LIB.a"
fi

XCF="$PKG/$FFI_MODULE.xcframework"
rm -rf "$XCF"
xcodebuild -create-xcframework \
  -library "$WORK/lib$LIB.a" -headers "$WORK/headers" \
  -output "$XCF" >/dev/null

# Only touch the Swift file when it changes, so Swift doesn't recompile needlessly.
swift_out="$PKG/Sources/SolitudeCore/SolitudeCore.swift"
mkdir -p "$(dirname "$swift_out")"
if ! cmp -s "$WORK/bindings/SolitudeCore.swift" "$swift_out"; then
  cp "$WORK/bindings/SolitudeCore.swift" "$swift_out"
fi

echo "Built $profile core (${archs[*]}) → ${XCF#"$ROOT"/}"

#!/usr/bin/env bash
# Builds the Rust core and packages it for Swift:
#   apple/SolitudeCore/SolitudeCoreFFI.xcframework        static library + C header (for SwiftPM)
#   apple/SolitudeCore/Sources/SolitudeCore/SolitudeCore.swift  generated bindings
#   target/swift-out/{lib,include}                        the same library and header at
#                                                         fixed paths (for the Xcode project)
#
# Usage: scripts/build-core.sh [--release] [--universal]
#   --release    optimised build (default: debug)
#   --universal  arm64 + x86_64 (default: this Mac's architecture)
#
# The Xcode project's SolitudeCore target runs it as its first build phase,
# with no flags: it reads CONFIGURATION and ARCHS from Xcode's environment.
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

# Host (build scripts, proc macros) and target are both macOS, so both build
# against the macOS SDK. Xcode puts its toolchain's clang first on PATH, which
# needs SDKROOT to find the system headers; outside Xcode, xcrun finds it.
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
# The deployment target comes from the package's platforms, so there's one place to change it.
macos_major="$(sed -n 's/.*\.macOS(\.v\([0-9]*\)).*/\1/p' "$PKG/Package.swift")"
[[ -n $macos_major ]] || { echo "error: no .macOS(.vN) platform in $PKG/Package.swift" >&2; exit 1; }
export MACOSX_DEPLOYMENT_TARGET="$macos_major.0"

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

# Only replace the xcframework when it changes, so Swift doesn't relink needlessly.
XCF="$PKG/$FFI_MODULE.xcframework"
xcodebuild -create-xcframework \
  -library "$WORK/lib$LIB.a" -headers "$WORK/headers" \
  -output "$WORK/$FFI_MODULE.xcframework" >/dev/null
if ! diff -rq "$WORK/$FFI_MODULE.xcframework" "$XCF" >/dev/null 2>&1; then
  rm -rf "$XCF"
  cp -R "$WORK/$FFI_MODULE.xcframework" "$XCF"
fi

# Fixed paths for the Xcode project, which can't know the xcframework's slice name.
# Copied only when changed, so Xcode doesn't relink or recompile needlessly.
OUT="$ROOT/target/swift-out"
mkdir -p "$OUT/lib" "$OUT/include/$FFI_MODULE"
copy_if_changed() { cmp -s "$1" "$2" || cp "$1" "$2"; }
copy_if_changed "$WORK/lib$LIB.a" "$OUT/lib/lib$LIB.a"
copy_if_changed "$WORK/headers/$FFI_MODULE/$FFI_MODULE.h" "$OUT/include/$FFI_MODULE/$FFI_MODULE.h"
copy_if_changed "$WORK/headers/$FFI_MODULE/module.modulemap" "$OUT/include/$FFI_MODULE/module.modulemap"

# Only touch the Swift file when it changes, so Swift doesn't recompile needlessly.
swift_out="$PKG/Sources/SolitudeCore/SolitudeCore.swift"
mkdir -p "$(dirname "$swift_out")"
if ! cmp -s "$WORK/bindings/SolitudeCore.swift" "$swift_out"; then
  cp "$WORK/bindings/SolitudeCore.swift" "$swift_out"
fi

echo "Built $profile core (${archs[*]}) → ${XCF#"$ROOT"/}"

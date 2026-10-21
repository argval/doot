#!/bin/sh
# Builds the Rust FFI crate for Apple Silicon macOS and packages it as
# macos/DootCore/Artifacts/DootFFI.xcframework, plus the generated UniFFI Swift
# wrapper in macos/DootCore/Sources/DootCore/. Both outputs are git-ignored.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG="$ROOT/macos/DootCore"
TARGET=aarch64-apple-darwin
export MACOSX_DEPLOYMENT_TARGET=14.2
# Release proc-macro dylibs get a malformed LINKEDIT from rustc's default strip step with
# Xcode 27's linker, and dyld refuses to load them ("can't find crate"). Skip stripping.
export CARGO_PROFILE_RELEASE_STRIP=none

need() { command -v "$1" >/dev/null 2>&1 || { echo "error: '$1' not found. $2" >&2; exit 1; }; }
need cargo "Install Rust: https://rustup.rs"
need rustup "Install Rust: https://rustup.rs"
need xcodebuild "Install Xcode and run: xcode-select --switch /Applications/Xcode.app"
need nm "Install the Xcode command line tools: xcode-select --install"
rustup target list --installed | grep -qx "$TARGET" ||
  { echo "error: Rust target $TARGET missing. Run: rustup target add $TARGET" >&2; exit 1; }
[ -f "$ROOT/core/ffi/Cargo.toml" ] ||
  { echo "error: $ROOT/core/ffi/Cargo.toml not found (doot-ffi crate missing)" >&2; exit 1; }

cd "$ROOT/core"
cargo build --locked --release -p doot-ffi --target "$TARGET"
LIB="$ROOT/core/target/$TARGET/release/libdoot_ffi.a"
[ -f "$LIB" ] || { echo "error: $LIB was not produced (check crate-type includes staticlib)" >&2; exit 1; }

# ort links statically; fail early if ONNX Runtime is missing from the archive.
SYMS="$(mktemp)"
nm -gU "$LIB" > "$SYMS" 2>/dev/null || true  # nm warns (exit 1) on non-object members
grep -Eq '[[:space:]]T[[:space:]]+_OrtGetApiBase$' "$SYMS" || { rm -f "$SYMS"; echo "error: _OrtGetApiBase not defined in $LIB (ONNX Runtime not statically linked)" >&2; exit 1; }
rm -f "$SYMS"

# Generate Swift bindings + C header + modulemap (UniFFI library mode).
GEN="$ROOT/core/target/uniffi-swift"
rm -rf "$GEN" && mkdir -p "$GEN"
cargo run --locked --release -q -p uniffi-bindgen -- \
  generate --library "$LIB" --language swift --out-dir "$GEN"

# Generated names follow the UniFFI namespace, e.g. doot_ffi.swift / doot_ffiFFI.h.
HEADER="$(ls "$GEN"/*FFI.h)"
SWIFT="$(ls "$GEN"/*.swift)"
[ -f "${HEADER%.h}.modulemap" ] || { echo "error: UniFFI produced no modulemap in $GEN" >&2; exit 1; }

# XCFramework headers dir must hold the header and a file named module.modulemap.
HDRS="$GEN/Headers"
mkdir -p "$HDRS"
cp "$HEADER" "$HDRS/"
cp "${HEADER%.h}.modulemap" "$HDRS/module.modulemap"

OUT="$PKG/Artifacts/DootFFI.xcframework"
rm -rf "$OUT"
xcodebuild -create-xcframework -library "$LIB" -headers "$HDRS" -output "$OUT"

mkdir -p "$PKG/Sources/DootCore"
cp "$SWIFT" "$PKG/Sources/DootCore/"

echo "XCFramework: $OUT"
echo "Swift wrapper: $PKG/Sources/DootCore/$(basename "$SWIFT")"

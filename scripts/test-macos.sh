#!/bin/sh
# Build and test the Swift bridge. --live also sends a WAV to the real providers.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
case "${1:-}" in
  ""|--live) ;;
  *) echo "Usage: $0 [--live]" >&2; exit 2 ;;
esac
mkdir -p "$ROOT/macos/build"
xcrun clang -std=c11 -Wall -Wextra -Werror -O2 -framework CoreAudio \
  "$ROOT/macos/AudioCaptureBuffer/CaptureBuffer.c" \
  "$ROOT/macos/AudioCaptureBufferTests/main.c" -o "$ROOT/macos/build/capture-buffer-tests"
"$ROOT/macos/build/capture-buffer-tests"
"$ROOT/scripts/build-macos.sh"
xcodebuild -quiet -project "$ROOT/macos/Doot.xcodeproj" -scheme Doot \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$ROOT/macos/build/DerivedData" CODE_SIGNING_ALLOWED=NO test
if [ "${1:-}" = "--live" ]; then
  cd "$ROOT"
  if [ -f .env ]; then set -a; . ./.env; set +a; fi
  "$ROOT/macos/build/DerivedData/Build/Products/Debug/DootSmoke" "$ROOT/testdata/en.wav"
fi

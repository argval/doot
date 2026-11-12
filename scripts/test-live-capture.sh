#!/bin/sh
# Opt-in live capture check: plays synthetic speech and sends system audio to Gemini Live.
# Save the Gemini API key in Doot first, and grant system audio access when macOS asks.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
"$ROOT/scripts/build-macos.sh"
xcodebuild -project "$ROOT/macos/Doot.xcodeproj" -scheme DootLiveCapture \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$ROOT/macos/build/DerivedData" CODE_SIGNING_ALLOWED=NO test

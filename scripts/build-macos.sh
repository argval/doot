#!/bin/sh
# Builds the Rust XCFramework, generates the Xcode project, and builds the Debug app.
# Does not launch the app. Add --skip-core to reuse an existing XCFramework.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
case "${1:-}" in
  ""|--skip-core) ;;
  *) echo "Usage: $0 [--skip-core]" >&2; exit 2 ;;
esac

command -v xcodegen >/dev/null 2>&1 || { echo "error: 'xcodegen' not found. Run: brew install xcodegen" >&2; exit 1; }
[ -f "$ROOT/macos/project.yml" ] || { echo "error: $ROOT/macos/project.yml not found" >&2; exit 1; }
[ "${1:-}" = "--skip-core" ] || "$ROOT/scripts/build-xcframework.sh"

cd "$ROOT/macos"
xcodegen generate
xcodebuild -project Doot.xcodeproj -scheme Doot -configuration Debug \
  -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO build

echo "App: $ROOT/macos/build/DerivedData/Build/Products/Debug/Doot.app"

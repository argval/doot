#!/bin/sh
# Runs real system capture for 30 minutes. Uses .env provider keys and may incur charges.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
case "${1:-}" in
  ""|--skip-core) ;;
  *) echo "Usage: $0 [--skip-core]" >&2; exit 2 ;;
esac
if [ "${1:-}" = --skip-core ]; then
  "$ROOT/scripts/build-macos.sh" --skip-core
else
  "$ROOT/scripts/build-macos.sh"
fi
xcodebuild -project "$ROOT/macos/Doot.xcodeproj" -scheme DootSoak \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$ROOT/macos/build/DerivedData" CODE_SIGNING_ALLOWED=NO \
  -parallel-testing-enabled NO -test-timeouts-enabled YES \
  -maximum-test-execution-time-allowance 2100 test

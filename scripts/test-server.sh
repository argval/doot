#!/bin/sh
# Server checks: type check, then the tests. Free and offline: the tests use a fake provider.
set -eu
cd "$(dirname "$0")/../server"
bun install --frozen-lockfile
bun run typecheck
bun test

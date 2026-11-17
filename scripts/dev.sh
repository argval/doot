#!/bin/sh
# Builds and launches the Debug app with an isolated local account server.
set -eu
umask 077
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD=full
MODE=
for option in "$@"; do
  case "$option" in
    --skip-core) BUILD=swift ;;
    --skip-build) BUILD=none ;;
    --server-only) MODE=--server-only; BUILD=none ;;
    --help|-h)
      echo "Usage: $0 [--skip-core | --skip-build | --server-only]"
      echo "Default: build Rust and Swift, start the local server, and open Doot."
      echo "--skip-core: rebuild Swift only. --skip-build: use the existing Debug app."
      echo "--server-only: run just the local account server. Ctrl+C stops the session."
      exit 0 ;;
    *) echo "Unknown option: $option. Use --help." >&2; exit 2 ;;
  esac
done
command -v bun >/dev/null 2>&1 || { echo "error: Bun is required." >&2; exit 1; }
if [ "$MODE" != "--server-only" ] && pgrep -x Doot >/dev/null 2>&1; then
  echo "error: Doot is already running. Quit it before starting the local dev session." >&2
  exit 1
fi
cd "$ROOT"
if [ ! -f .env ]; then
  echo "error: Copy .env.example to .env in the repo root and add a speech provider key." >&2
  exit 1
fi
(cd server && bun install --frozen-lockfile)
bun run --env-file="$ROOT/.env" "$ROOT/server/src/dev.ts" --check
case "$BUILD" in
  full) "$ROOT/scripts/build-macos.sh" ;;
  swift) "$ROOT/scripts/build-macos.sh" --skip-core ;;
esac
mkdir -p "$ROOT/.dev"
chmod 700 "$ROOT/.dev"
# Keep the server attached to this terminal so Ctrl+C stops the session.
set --
[ -z "$MODE" ] || set -- "$MODE"
exec bun run --env-file="$ROOT/.env" "$ROOT/server/src/dev.ts" "$@"

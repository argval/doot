#!/bin/sh
# Rust checks. Unit tests are free and offline. Add --live to also run the live tests
# (real Deepgram + LLM, ~20 s, costs a little; needs the keys from .env.example).
set -eu
cd "$(dirname "$0")/../core"
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
if [ "${1:-}" = "--live" ]; then
  [ -f ../.env ] && set -a && . ../.env && set +a
  cargo test -p doot-core --test live -- --ignored --test-threads=3
fi

#!/bin/sh
# Rust checks. Unit tests are free and offline. Add --live to also run the live tests
# (real Gemini Live, OpenAI Realtime and Sarvam, costs a little; needs
# GEMINI_API_KEY, OPENAI_API_KEY and SARVAM_API_KEY, see .env.example).
set -eu
cd "$(dirname "$0")/../core"
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
if [ "${1:-}" = "--live" ]; then
  [ -f ../.env ] && set -a && . ../.env && set +a
  cargo test -p doot-core --test live -- --ignored --test-threads=2
fi

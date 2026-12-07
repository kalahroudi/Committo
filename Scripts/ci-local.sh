#!/usr/bin/env bash
# Runs the CI checks locally: the Linux job in Docker via nektos/act, the macOS job natively.
# Needs: act, and a running Docker engine (Colima or Docker Desktop). Usage: Scripts/ci-local.sh [linux|engine|macos|all]
set -euo pipefail
cd "$(dirname "$0")/.."
what="${1:-all}"

linux() {
  # --container-daemon-socket - : Colima cannot bind-mount its docker socket into the job container.
  act -j core-linux --container-architecture linux/arm64 -P ubuntu-latest=swift:6.0 --container-daemon-socket -
}
engine() {
  local CARGO; CARGO=$(command -v cargo || ls "$HOME"/.rustup/toolchains/*/bin/cargo 2>/dev/null | head -1)
  local BIN; BIN=$(dirname "$CARGO")
  (cd engine && PATH="$BIN:$PATH" "$CARGO" fmt --check && PATH="$BIN:$PATH" "$CARGO" clippy --all-targets -- -D warnings && PATH="$BIN:$PATH" "$CARGO" test && PATH="$BIN:$PATH" "$CARGO" build --release)
}
macos() {
  swift build -c release
  swift test
  swift test --sanitize=address
  swift test --sanitize=thread
  swift test --sanitize=undefined
}

case "$what" in
  linux) linux ;;
  engine) engine ;;
  macos) engine; macos ;;
  all) linux; engine; macos ;;
  *) echo "usage: $0 [linux|engine|macos|all]"; exit 2 ;;
esac

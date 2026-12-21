#!/bin/sh
# SPEC §16 benchmarks on a generated repository (a few minutes, about 2 GB of temporary space).
# Sizes: BENCH_COMMITS, BENCH_FILES, BENCH_CLEAN_FILES, BENCH_SCAN_FILES, BENCH_RUNS.
set -eu
cd "$(dirname "$0")/.."
command -v cargo >/dev/null 2>&1 || PATH="/opt/homebrew/opt/rustup/bin:$HOME/.cargo/bin:$PATH"
cargo build --release --manifest-path engine/Cargo.toml
COMMITTO_ENGINE="$PWD/engine/target/release/committo-engine" swift run -c release committo-bench

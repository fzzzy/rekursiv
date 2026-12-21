#!/usr/bin/env bash
# Image-free checks, including RTL against the architectural model.
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/lint.sh
cargo test --locked --profile quick --workspace -- --test-threads=2
cargo run --locked -p rekursiv-sim -- --microcode microcode/allocation.uc
cargo run --locked -p rekursiv-sim -- --microcode microcode/collection.uc

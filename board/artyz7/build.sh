#!/usr/bin/env bash
# Build Stage 1 (ROM-booted hello.uc + display.uc) for Digilent Arty Z7-20.
# Generates the 512-entry boot ROM images (without the RAM collector so both
# fit inside DEPTH=512: 425 and 281 records) and runs Vivado.
# Needs Rust/Cargo and Vivado (set VIVADO, default `vivado`).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
out="$here/build"
mkdir -p "$out"

(
    cd "$root"
    cargo run --release --locked -p rekursiv-model --example boot_stream -- \
        board/mega65/hello.uc "$out/hello_boot.mem" 8192 4096 none
    cargo run --release --locked -p rekursiv-model --example boot_stream -- \
        board/mega65/display.uc "$out/display_boot.mem" 8192 4096 none
)

"${VIVADO:-vivado}" -mode batch -nojournal -log "$out/vivado.log" -source "$here/build.tcl" </dev/null

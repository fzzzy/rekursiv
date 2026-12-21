#!/usr/bin/env bash
# Test the cached object memory against the SDRAM chip model.
set -euo pipefail
params=()
args=()
if [[ $# -gt 0 ]]; then
    params=(-GCACHE_BITS=14 -GQUEUE_BITS=4)
    args=("+trace=$(realpath "$1")")
fi
cd "$(dirname "$0")/.."
mkdir -p build
verilator -GFAST_HITS="${FAST_HITS:-0}" -GWORD_CACHE="${WORD_CACHE:-0}" -GOPEN_ROW="${OPEN_ROW:-0}" "${params[@]}" -GCLK_HZ="${CLK_HZ:-25200000}" --binary --timing -j 0 -Wno-fatal -Wno-lint -Wno-style --Mdir build/object_memory_sim \
    --top-module object_memory_tb sim/object_memory_tb.sv sim/memory_stats.sv sim/sdram_model.sv rtl/object_memory.sv rtl/sdram.sv \
    > build/object_memory_sim.log 2>&1 || { tail -30 build/object_memory_sim.log; exit 1; }
build/object_memory_sim/Vobject_memory_tb "${args[@]}"

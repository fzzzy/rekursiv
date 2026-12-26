#!/usr/bin/env bash
# Regression test for axi_hp_object_memory (including HP0 drain across core_rst_i).
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
verilator --binary --timing -j 0 -Wall -Wno-UNUSED -Wno-DECLFILENAME \
    --Mdir build/axi_hp_object_memory_sim \
    --top-module axi_hp_object_memory_tb \
    sim/axi_hp_object_memory_tb.sv rtl/axi_hp_object_memory.sv \
    > build/axi_hp_object_memory_sim.log 2>&1 || { tail -30 build/axi_hp_object_memory_sim.log; exit 1; }
build/axi_hp_object_memory_sim/Vaxi_hp_object_memory_tb

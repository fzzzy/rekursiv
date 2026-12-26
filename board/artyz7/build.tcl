# Non-project Vivado build of Rekursiv Stage 1 on Arty Z7-20 (xc7z020clg400-1).
# Prefer running via board/artyz7/build.sh; if invoked directly on a clean
# checkout, generate the missing Stage 1 boot ROM images first.
set part xc7z020clg400-1
set here [file dirname [file normalize [info script]]]
set root [file normalize $here/../..]
set out  $here/build
file mkdir $out

foreach {uc mem} [list \
    $root/board/mega65/hello.uc   $out/hello_boot.mem \
    $root/board/mega65/display.uc $out/display_boot.mem] {
    if {![file exists $mem]} {
        exec cargo run --manifest-path $root/Cargo.toml --release --locked \
            -p rekursiv-model --example boot_stream -- $uc $mem 8192 4096 none >@stdout 2>@stderr
    }
}

read_verilog -sv [list \
    $here/rtl/artyz7_top.sv \
    $here/rtl/boot_rom.sv \
    $here/rtl/bram_object_memory.sv \
    $root/board/mega65/rtl/display.sv \
    $root/board/mega65/rtl/hex_display.sv \
    $root/board/mega65/rtl/perf_counters.sv \
    $root/board/mega65/rtl/tmds_encoder.sv \
    $root/board/mega65/rtl/tmds_serialiser.sv \
    $root/rtl/hardfloat.sv \
    $root/rtl/logik.sv \
    $root/rtl/logik_io.sv \
    $root/rtl/logik_sequencer.sv \
    $root/rtl/logik_stacks.sv \
    $root/rtl/logik_store.sv \
    $root/rtl/numerik.sv \
    $root/rtl/numerik_alu.sv \
    $root/rtl/numerik_fp32.sv \
    $root/rtl/numerik_fp64.sv \
    $root/rtl/objekt.sv \
    $root/rtl/objekt_directory.sv \
    $root/rtl/objekt_exchange.sv \
    $root/rtl/objekt_gc.sv \
    $root/rtl/objekt_transfer.sv]

read_mem [list $out/hello_boot.mem $out/display_boot.mem]
read_xdc $here/arty_z7_20.xdc

synth_design -top artyz7_top -part $part \
    -include_dirs [list $root $root/rtl $root/vendor/hardfloat/source $root/vendor/hardfloat/source/RISCV]

# Avoid Vivado 2026.1 block RAM power opt stall (same as MEGA65 build.tcl)
opt_design -retarget -propconst -sweep -bufg_opt
place_design -directive Explore
phys_opt_design -directive AggressiveExplore
route_design -directive Explore
phys_opt_design -directive AggressiveExplore

report_utilization    -file $out/utilization.rpt
report_utilization -hierarchical -hierarchical_depth 3 -file $out/utilization_modules.rpt
report_timing_summary -file $out/timing.rpt
report_drc            -file $out/drc.rpt

if {[get_property SLACK [get_timing_paths -setup]] < 0 ||
    [get_property SLACK [get_timing_paths -hold]]  < 0} {
    error "timing not met, see $out/timing.rpt"
}
write_bitstream -force $out/rekursiv_artyz7.bit

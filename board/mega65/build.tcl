# Non-project Vivado build of the MEGA65 R6 rekursiv core. Run via build.sh.
set part xc7a200tfbg484-2
set here [file dirname [file normalize [info script]]]
set root [file normalize $here/../..]
set out  $here/build
file mkdir $out

read_verilog [list $root/vendor/picorv32/picorv32.v]
read_verilog -sv [concat [glob $here/rtl/*.sv] \
    [list $root/rtl/hardfloat.sv $root/rtl/logik.sv $root/rtl/logik_io.sv \
          $root/rtl/logik_sequencer.sv $root/rtl/logik_stacks.sv $root/rtl/logik_store.sv \
          $root/rtl/numerik.sv $root/rtl/numerik_alu.sv $root/rtl/numerik_fp32.sv \
          $root/rtl/numerik_fp64.sv $root/rtl/objekt.sv $root/rtl/objekt_directory.sv \
          $root/rtl/objekt_exchange.sv $root/rtl/objekt_gc.sv $root/rtl/objekt_transfer.sv]]
read_mem $out/loader.mem
read_xdc $here/mega65r6.xdc

set fast 0
if {[info exists ::env(FAST_CORE)]} { set fast $::env(FAST_CORE) }
if {$fast ni {0 1}} { error "FAST_CORE must be 0 or 1" }
set parameters [list FAST_CORE=$fast]
foreach {name allowed} {MEMORY_PROFILE {0 1 2 3 4 5 6} NAM_WORDS {256 512 1024 2048 4096} STACK_WORDS {32 64 128 256 512 1024}} {
    if {[info exists ::env(REKURSIV_$name)]} {
        set size $::env(REKURSIV_$name)
        if {$size ni $allowed} { error "unsupported $name" }
        lappend parameters $name=$size
    }
}
synth_design -top mega65_top -part $part -generic $parameters \
    -include_dirs [list $root $root/rtl $root/vendor/hardfloat/source $root/vendor/hardfloat/source/RISCV]
# Vivado 2026.1 can stall on the block RAM power optimization pass.
# Select the logic and clock buffer optimizations explicitly to skip it.
opt_design -retarget -propconst -sweep -bufg_opt
place_design
route_design

report_utilization    -file $out/utilization.rpt
report_utilization -hierarchical -hierarchical_depth 3 -file $out/utilization_modules.rpt
report_timing_summary -report_unconstrained -file $out/timing.rpt
# The worst setup paths, one per endpoint, to see what limits the clock.
report_timing -setup -max_paths 50 -nworst 1 -unique_pins -file $out/timing_paths.rpt
write_checkpoint -force $out/routed.dcp
report_drc            -file $out/drc.rpt

if {[get_property SLACK [get_timing_paths -setup]] < 0 ||
    [get_property SLACK [get_timing_paths -hold]]  < 0} {
    error "timing not met, see $out/timing.rpt"
}
write_bitstream -force $out/rekursiv.bit

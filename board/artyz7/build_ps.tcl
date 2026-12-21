# Vivado project-mode build of Rekursiv Stage 2 (Zynq PS + DDR3 HP0 + GP0 bridge + HDMI)
# Generates both the bitstream and ps7_init.tcl for XSDB JTAG bring-up.
set part xc7z020clg400-1
set cpu_div [expr {[info exists env(CPU_DIV)] ? $env(CPU_DIV) : 40}]
set clk_hz  [expr {[info exists env(CLK_HZ)]  ? $env(CLK_HZ)  : 25195313}]
puts "Building Arty Z7-20 PS7 with CPU_DIV=$cpu_div CLK_HZ=$clk_hz" 
set here [file dirname [file normalize [info script]]]
set root [file normalize $here/../..]
set out  $here/build_ps
set proj $out/proj
file delete -force $proj
file mkdir $out

set_param board.repoPaths [list $here/board_files]
create_project -force rekursiv_ps $proj -part $part
set_property board_part digilentinc.com:arty-z7-20:part0:1.1 [current_project]

# 1. Create Zynq PS7 Block Design with Arty Z7-20 DDR3/UART/SD/USB preset + GP0 + HP0
create_bd_design ps7_bd
create_bd_cell -type ip -vlnv xilinx.com:ip:processing_system7:5.5 ps7
apply_bd_automation -rule xilinx.com:bd_rule:processing_system7 \
    -config {make_external "FIXED_IO, DDR" apply_board_preset "1"} [get_bd_cells ps7]

set_property -dict [list \
    CONFIG.PCW_USE_M_AXI_GP0 {1} \
    CONFIG.PCW_USE_S_AXI_HP0 {1} \
    CONFIG.PCW_S_AXI_HP0_DATA_WIDTH {64} \
] [get_bd_cells ps7]

# Expose external AXI clock + GP0 + HP0 ports to our SystemVerilog top
create_bd_port -dir I -type clk -freq_hz $clk_hz axi_clk
connect_bd_net [get_bd_ports axi_clk] \
    [get_bd_pins ps7/M_AXI_GP0_ACLK] \
    [get_bd_pins ps7/S_AXI_HP0_ACLK]

make_bd_intf_pins_external -name M_AXI_GP0 [get_bd_intf_pins ps7/M_AXI_GP0]
make_bd_intf_pins_external -name S_AXI_HP0 [get_bd_intf_pins ps7/S_AXI_HP0]

set_property CONFIG.ASSOCIATED_BUSIF {M_AXI_GP0:S_AXI_HP0} [get_bd_ports axi_clk]
set_property CONFIG.PROTOCOL {AXI3} [get_bd_intf_ports M_AXI_GP0]
set_property CONFIG.PROTOCOL {AXI3} [get_bd_intf_ports S_AXI_HP0]
set_property CONFIG.DATA_WIDTH {64} [get_bd_intf_ports S_AXI_HP0]

assign_bd_address
validate_bd_design
save_bd_design
generate_target all [get_files ps7_bd.bd]

# Save ps7_init.tcl so XSDB can initialize DDR3 and M_AXI_GP0/S_AXI_HP0 over JTAG
set ps7_init_files [glob -nocomplain $proj/rekursiv_ps.gen/sources_1/bd/ps7_bd/ip/ps7_bd_ps7_0/ps7_init.tcl]
if {[llength $ps7_init_files] > 0} {
    file copy -force [lindex $ps7_init_files 0] $out/ps7_init.tcl
}

# 2. Add Rekursiv & Arty Z7 RTL sources
add_files -fileset sources_1 [list \
    $here/rtl/artyz7_ps_top.sv \
    $here/rtl/axi_hp_object_memory.sv \
    $here/rtl/display_fb.sv \
    $here/rtl/ps_bridge.sv \
    $root/board/mega65/rtl/display.sv \
    $root/board/mega65/rtl/hex_display.sv \
    $root/board/mega65/rtl/perf_counters.sv \
    $root/board/mega65/rtl/tmds_encoder.sv \
    $root/board/mega65/rtl/tmds_serialiser.sv \
    $root/board/mega65/rtl/workstation.sv \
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

add_files -fileset constrs_1 [list $here/arty_z7_20.xdc]
set_property top artyz7_ps_top [current_fileset]
set_property generic [list CPU_DIV=$cpu_div CLK_HZ=$clk_hz] [current_fileset]
set_property include_dirs [list $root $root/rtl $root/vendor/hardfloat/source $root/vendor/hardfloat/source/RISCV] [current_fileset]

# 3. Synthesize, optimize (skipping BRAM power opt stall), place, route, bitstream
launch_runs synth_1 -jobs 8
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] != "100%"} {
    error "synth_1 failed"
}
open_run synth_1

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

write_bitstream -force $out/rekursiv_artyz7_ps.bit
# Export hardware XSA (also contains ps7_init.tcl)

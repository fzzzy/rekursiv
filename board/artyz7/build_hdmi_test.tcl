set part xc7z020clg400-1
set here [file dirname [file normalize [info script]]]
set root [file normalize $here/../..]
set out  $here/build
file mkdir $out

read_verilog -sv [list \
    $here/rtl/artyz7_hdmi_test.sv \
    $root/board/mega65/rtl/tmds_encoder.sv \
    $root/board/mega65/rtl/tmds_serialiser.sv]
read_xdc $here/arty_z7_20.xdc

synth_design -top artyz7_hdmi_test -part $part
opt_design
place_design
route_design

report_timing_summary -file $out/hdmi_test_timing.rpt
report_utilization    -file $out/hdmi_test_utilization.rpt
write_bitstream -force $out/artyz7_hdmi_test.bit

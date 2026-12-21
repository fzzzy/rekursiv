## Digilent Arty Z7-20 (xc7z020clg400-1) constraints for Rekursiv

## 125 MHz PL System Clock
set_property -dict { PACKAGE_PIN H16    IOSTANDARD LVCMOS33 } [get_ports { clk_i }]
create_clock -add -name sys_clk_pin -period 8.00 -waveform {0 4} [get_ports { clk_i }]

## Switches
set_property -dict { PACKAGE_PIN M20    IOSTANDARD LVCMOS33 } [get_ports { sw_i[0] }]
set_property -dict { PACKAGE_PIN M19    IOSTANDARD LVCMOS33 } [get_ports { sw_i[1] }]

## Buttons
set_property -dict { PACKAGE_PIN D19    IOSTANDARD LVCMOS33 } [get_ports { btn_i[0] }]
set_property -dict { PACKAGE_PIN D20    IOSTANDARD LVCMOS33 } [get_ports { btn_i[1] }]
set_property -dict { PACKAGE_PIN L20    IOSTANDARD LVCMOS33 } [get_ports { btn_i[2] }]
set_property -dict { PACKAGE_PIN L19    IOSTANDARD LVCMOS33 } [get_ports { btn_i[3] }]

## LEDs
set_property -dict { PACKAGE_PIN R14    IOSTANDARD LVCMOS33 } [get_ports { led_o[0] }]
set_property -dict { PACKAGE_PIN P14    IOSTANDARD LVCMOS33 } [get_ports { led_o[1] }]
set_property -dict { PACKAGE_PIN N16    IOSTANDARD LVCMOS33 } [get_ports { led_o[2] }]
set_property -dict { PACKAGE_PIN M14    IOSTANDARD LVCMOS33 } [get_ports { led_o[3] }]

## HDMI TX (TMDS_33)
set_property -dict { PACKAGE_PIN L17    IOSTANDARD TMDS_33  } [get_ports { hdmi_tx_clk_n }]
set_property -dict { PACKAGE_PIN L16    IOSTANDARD TMDS_33  } [get_ports { hdmi_tx_clk_p }]
set_property -dict { PACKAGE_PIN K18    IOSTANDARD TMDS_33  } [get_ports { hdmi_tx_d_n[0] }]
set_property -dict { PACKAGE_PIN K17    IOSTANDARD TMDS_33  } [get_ports { hdmi_tx_d_p[0] }]
set_property -dict { PACKAGE_PIN J19    IOSTANDARD TMDS_33  } [get_ports { hdmi_tx_d_n[1] }]
set_property -dict { PACKAGE_PIN K19    IOSTANDARD TMDS_33  } [get_ports { hdmi_tx_d_p[1] }]
set_property -dict { PACKAGE_PIN H18    IOSTANDARD TMDS_33  } [get_ports { hdmi_tx_d_n[2] }]
set_property -dict { PACKAGE_PIN J18    IOSTANDARD TMDS_33  } [get_ports { hdmi_tx_d_p[2] }]

## Asynchronous/multi-ratio crossing from clk_cpu (21.0 MHz) to clk_pix (25.2 MHz)
## Display BRAM read port & vblank-sampled debug/monitor hex panels are tolerant of 1-frame skew.
set_false_path -from [get_clocks -of_objects [get_pins mmcm/CLKOUT2]] -to [get_clocks -of_objects [get_pins mmcm/CLKOUT1]]

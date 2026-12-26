# Reloads ONLY the ARM Cortex-A9 firmware ELF over JTAG without touching the PL or DDR3 image!
# Useful when iterating on UART HID firmware while Smalltalk-80 is already in DDR3.
set here [file dirname [file normalize [info script]]]
set elf  $here/firmware/target/armv7a-none-eabi/release/artyz7-firmware
connect
after 200
targets -set -nocase -filter {name =~ "ARM*#0"}
stop
dow $elf
con
after 500
targets -set -nocase -filter {name =~ "APU*"}
puts [format {PL STATUS : 0x%08x} [mrd -force -value 0x40000000]]
puts [format {HOST[3]   : 0x%08x} [mrd -force -value 0x4000004C]]
puts [format {HOST[6]   : 0x%08x} [mrd -force -value 0x40000058]]

# XSDB launcher for Rekursiv Stage 2 on Digilent Arty Z7-20.
# Usage:
#   xsdb board/artyz7/run_ps.tcl <BOOT.boo> [REKURSIV.IMG]
set here [file dirname [file normalize [info script]]]
set bit  $here/build_ps/rekursiv_artyz7_ps.bit
set init $here/build_ps/ps7_init.tcl
set elf  $here/firmware/target/armv7a-none-eabi/release/artyz7-firmware

if {$argc < 1} {
    puts stderr "usage: xsdb board/artyz7/run_ps.tcl <BOOT.boo> \[REKURSIV.IMG\]"
    exit 1
}
set boo [file normalize [lindex $argv 0]]
set img ""
if {$argc >= 2} {
    set img [file normalize [lindex $argv 1]]
}

set boo_bytes [file size $boo]
set rec_count [expr {$boo_bytes / 8}]
set store_sectors 0
if {$img ne ""} {
    set store_sectors [expr {[file size $img] / 512}]
}

puts "=== Rekursiv Arty Z7-20 Launch ==="
puts "Bitstream : $bit"
puts "Boot file : $boo ($rec_count records)"
if {$img ne ""} {
    puts "Store img : $img ($store_sectors sectors)"
}

connect
after 300

# 1. Halt CPU0 and run ps7_init BEFORE programming PL (standard Xilinx/Vitis order)
targets -set -nocase -filter {name =~ "APU*"}
rst -system
after 500
targets -set -nocase -filter {name =~ "APU*"}
source $init
ps7_init

# 2. Program PL FPGA fabric
puts "Programming xc7z020 PL..."
fpga -file $bit
after 200

# 3. Enable PS-PL level shifters & bridges after PL is configured
targets -set -nocase -filter {name =~ "APU*"}
ps7_post_config
after 100

# 4. Download boot stream (+ optional REKURSIV.IMG) and ARM firmware into DDR3
targets -set -nocase -filter {name =~ "ARM*#0"}
stop

# Write 16-byte RKBO header at 0x0200_0000
mwr 0x02000000 0x524B424F
mwr 0x02000004 $rec_count
mwr 0x02000008 $store_sectors
mwr 0x0200000C 0

puts "Downloading $boo ($boo_bytes bytes) to DDR3 0x02000010..."
dow -data $boo 0x02000010

if {$img ne ""} {
    puts "Downloading $img to DDR3 0x0C000000..."
    dow -data $img 0x0C000000
}

puts "Downloading ARM host firmware $elf..."
dow $elf
con
after 1000

# Read back PL bridge status & debug words over AXI GP0 to verify!
targets -set -nocase -filter {name =~ "APU*"}
puts [format {PL MAGIC  : 0x%08x} [mrd -force -value 0x40000014]]
puts [format {PL BUILD  : 0x%08x} [mrd -force -value 0x4000000C]]
puts [format {PL STATUS : 0x%08x} [mrd -force -value 0x40000000]]
puts [format {DEBUG[0]  : 0x%08x} [mrd -force -value 0x40000020]]
puts [format {DEBUG[1]  : 0x%08x} [mrd -force -value 0x40000024]]
puts [format {DEBUG[2]  : 0x%08x} [mrd -force -value 0x40000028]]
puts [format {DEBUG[3]  : 0x%08x} [mrd -force -value 0x4000002C]]
puts [format {DEBUG[4]  : 0x%08x} [mrd -force -value 0x40000030]]
puts [format {DEBUG[5]  : 0x%08x} [mrd -force -value 0x40000034]]
puts [format {DEBUG[7]  : 0x%08x} [mrd -force -value 0x4000003C]]
puts [format {HOST[0]   : 0x%08x} [mrd -force -value 0x40000040]]
puts [format {HOST[3]   : 0x%08x} [mrd -force -value 0x4000004C]]
puts [format {HOST[6]   : 0x%08x} [mrd -force -value 0x40000058]]

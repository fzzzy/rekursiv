# XSDB launcher for Rekursiv Stage 2 on Digilent Arty Z7-20.
# Usage:
#   xsdb board/artyz7/run_ps.tcl <BOOT.boo> [REKURSIV.IMG]
#
# Programs PL bitstream, runs ps7_init (DDR3 + GP0/HP0 + UART0), downloads
# BOOT.boo (+ optional REKURSIV.IMG) and the ARM host ELF into DDR3, and
# starts Cortex-A9 CPU0!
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

# 1. Program PL FPGA fabric
puts "Programming xc7z020 PL..."
fpga -file $bit

# 2. Reset APU & run ps7_init (initializes 512 MB DDR3, UART0, GP0/HP0 bridges)
targets -set -nocase -filter {name =~ "APU*"}
rst -system
after 200
source $init
ps7_init
ps7_post_config
after 100

# 3. Halt ARM CPU0 and write header + boot stream (+ optional REKURSIV.IMG) into DDR3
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
after 500

# Read back PL bridge status & debug words over AXI GP0 to verify!
puts "PL MAGIC  : [mrd -value 0x40000014]"
puts "PL BUILD  : [mrd -value 0x4000000C]"
puts "PL STATUS : [mrd -value 0x40000000]"
puts "DEBUG[0]  : [mrd -value 0x40000020]"
puts "DEBUG[1]  : [mrd -value 0x40000024]"
puts "DEBUG[2]  : [mrd -value 0x40000028]"
puts "DEBUG[3]  : [mrd -value 0x4000002C]"
puts "DEBUG[4]  : [mrd -value 0x40000030]"
puts "DEBUG[5]  : [mrd -value 0x40000034]"
puts "DEBUG[7]  : [mrd -value 0x4000003C]"
puts "HOST[0]   : [mrd -value 0x40000040]"
puts "HOST[3]   : [mrd -value 0x4000004C]"
puts "HOST[6]   : [mrd -value 0x40000058]"

# MEGA65 R6

LOGIK, NUMERIK and OBJEKT run alongside a PicoRV32 disk processor. The board
supplies SDRAM, SD storage, video, keyboard and joystick-port mouse input.
The Rust host tools prepare the SD files. The desktop runs from those files
without a host connection.

## Simulate the SD card

On Linux, install stable Rust and Cargo, a C/C++ toolchain, Make,
Verilator 5, Python 3, `sfdisk` and `mkfs.fat`.
The disk processor uses a bare-metal RISC-V target. From the repository root run

```sh
rustup target add riscv32im-unknown-none-elf
rustup component add llvm-tools-preview
COLLECTOR=none board/mega65/sim.sh board/mega65/paging.uc +check_paging +cycles=100000000
```

This simulation can take several minutes. Without a collector the 1,300
allocations overflow the 1,024 simulated pager slots. The processor refills
objects 1 and 200 from the disk and reads object 1,300 from RAM. The test
checks PAGE, 1300, 1101, 1 and DONE on the debug panel. The microprogram then
loops. Use the completion check to distinguish a successful refill from a
timeout. The real board uses a larger pager, so its field values differ.

## Prepare a desktop

```sh
board/mega65/smalltalk.sh board/mega65/build/st80 artifacts/st80/VirtualImage
```

The optional third argument is the store size in MiB. The default is 32.
The input is the same [Xerox image](emulator.md) used on the desktop.
Keep these files together and back up an existing SD store before replacing it.

| File | Purpose |
| --- | --- |
| REKURSIV.FW | Disk processor firmware |
| REKURSIV.BOO | Microcode, collector and service boot records |
| REKURSIV.IMG | Writable object store initialized from the image |

## R6 pin map

The [constraints](../board/mega65/mega65r6.xdc) map the ports of
[mega65_top](../board/mega65/rtl/mega65_top.sv) to the package balls in
Trenz Electronic’s [TE0765 revision 06 schematic](https://github.com/MEGA65/mega65-user-guide/blob/e04ae2a75718a2b88432b2e1183f784422f398ed/assets/TE0765-06.PDF).
See PDF pages 4–8 for FPGA banks 13–16, 34 and 35. The pin list follows
bank order so each group can be checked against its schematic sheet.

A few names differ between the RTL and the board. Keyboard ports 0–2
correspond to KB_IO1–3. The SPI chip selects use D3 on each SD socket.
The joystick outputs reach the controller ports through DBG0–9 and the
paddle discharge line is the Pulse-discharge net. The differential video
outputs use TMDS_33. All other listed ports use LVCMOS33.

## Hardware procedure

Install the Rust target and LLVM tools listed above. Put Vivado and MEGA65
`bit2core` on `PATH` or set `VIVADO` and `BIT2CORE` to the executables.
From the repository root, run `board/mega65/build.sh`. The core and reports
go in `board/mega65/build/`. The same `REKURSIV.COR` runs both examples below.

For a first boot without a Xerox image, use the default
[`hello.uc`](../board/mega65/hello.uc). The build produces `REKURSIV.FW`
and `REKURSIV.BOO`. The firmware also opens `REKURSIV.IMG` before it starts
the processor, even though this program never pages. To create an empty
store for the demo, run

```sh
(
  cd board/mega65/firmware || exit 1
  if [ -e ../build/REKURSIV.IMG ]; then
    echo "Keeping the existing REKURSIV.IMG"
    exit 0
  fi
  cargo run --locked --target "$(rustc -vV | sed -n 's/^host: //p')" \
    --example mkstore -- ../build/REKURSIV.IMG 4 65536
)
```

Copy the three files to the root of the internal FAT32 SD card, preserving
any existing store first. Select the core using the usual R6 procedure.
Look for `524B5631` on the left panel, followed by `0000000B`, `00000016`
and `00000021`. Row 7 should keep counting.

For Smalltalk, use all three files from `board/mega65/build/st80/` instead. Check the
first frame, keyboard, mouse and paging on the board.

## Build and test results

On 21 December 2026, Vivado 2026.1 routed the R6 design for the
`xc7a200tfbg484-2` at 25.2 MHz. Worst setup slack was +1.678 ns and worst
hold slack was +0.073 ns. The design used 43,265 LUTs and 336.5 of 365
block RAM tiles. See `timing.rpt`, `utilization.rpt` and `drc.rpt` in the
build directory for the results of your run.

All internal endpoints were constrained. The constraints omit external
delays for 28 inputs and 73 outputs. Vivado also warned about asynchronous
reset paths to block RAM controls. The `hello` and paging programs passed
in simulation. This revision still needs a run on physical hardware.

## Clock experiment

The default is 25.2 MHz. Set FAST_CORE=1 for an experimental 50.4 MHz
build. The pixel and serializer clocks stay at 25.2 and 126 MHz. The
machine uses the MMCM fractional output, with the same 630 MHz VCO.
All clocks remain related and timed. Reset releases through separate
shift registers. Display reads use the pixel port. The panel samples
status on vertical blanking. Keyboard, button debounce, workstation,
panel and SPI dividers follow the machine rate. Firmware polls completion
bits. SDRAM gets an extra row setup cycle and longer refresh recovery.
These simulations check protocol and data, leaving external pin timing
and on-board behavior to verify before use.

```sh
CLK_HZ=50400000 board/mega65/sim/sdram.sh
CLK_HZ=50400000 board/mega65/sim/object_memory.sh
CLK_HZ=50400000 COLLECTOR=none board/mega65/sim.sh board/mega65/paging.uc +check_paging +cycles=200000000
FAST_CORE=1 board/mega65/build.sh
```

The original b0207f0 route with Vivado 2026.1 used 43,265 LUTs,
20,504 registers and 336.5 BRAM tiles. Worst setup and hold slack
were +1.678 and +0.073 ns. The slowest path crossed binary64 arithmetic
from operand B to the result register (37.764 ns data path). There
were no unconstrained internal endpoints, but 28 inputs and 73 outputs
lacked external delays. The build retains its timing check before
bitstream generation.

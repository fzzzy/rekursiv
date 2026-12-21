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
`xc7a200tfbg484-2`, which has 365 block RAM tiles. All runs used
25.2 MHz except the clock trial. Profiles 0 through 6 used the default
stack and NAM sizes and varied only `REKURSIV_MEMORY_PROFILE`. The
table shows worst setup and hold slack after routing.

| Configuration | LUTs | Registers | BRAM tiles | Setup (ns) | Hold (ns) |
| --- | ---: | ---: | ---: | ---: | ---: |
| b0207f0 reference | 43,265 | 20,504 | 336.5 | +1.678 | +0.073 |
| 50.4 MHz, 7346210 | 45,207 | 20,594 | 336.5 | -13.035 | +0.070 |
| 4,096 NAM words, 512 per stack | 42,959 | 18,971 | 344 | +1.195 | +0.059 |
| 0 · original | 41,014 | 18,100 | 336.5 | +1.982 | +0.083 |
| 1 · early request | 41,317 | 18,110 | 336.5 | +0.974 | +0.082 |
| 2 · BRAM forwarding | 41,023 | 18,095 | 336.5 | +1.462 | +0.083 |
| 3 · 32 physical words | 41,086 | 18,132 | 336.5 | +1.116 | +0.053 |
| 4 · 32 Fetch entries | 41,332 | 18,121 | 336.5 | +0.965 | +0.055 |
| 5 · Fetch on read completion | 41,425 | 18,106 | 336.5 | +0.850 | +0.081 |
| 6 · early request and BRAM forwarding (default) | 41,378 | 18,108 | 336.5 | +2.369 | +0.070 |

The [memory experiments](performance.md#resident-access-experiments)
compare guest costs at a fixed clock. The [R6 desktop readings](performance.md#physical-mega65-r6-baseline)
support using profile 6 by default. It combines early requests with BRAM forwarding.
To reproduce early requests alone, select profile 1 for both runs.

```sh
REKURSIV_MEMORY_PROFILE=1 board/mega65/build.sh
REKURSIV_MEMORY_PROFILE=1 COLLECTOR=none board/mega65/sim.sh board/mega65/paging.uc +check_paging +cycles=200000000
```

All internal endpoints were constrained. The constraints omit external
delays for 28 inputs and 73 outputs. Vivado also warned about asynchronous
reset paths to block RAM controls. Check `timing.rpt`, `timing_paths.rpt`,
`utilization.rpt` and `drc.rpt` in the build directory after each run.
The `hello` and paging programs passed in simulation. Physical SD
traffic, visible responsiveness and tearing still need measurements
on an R6.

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

The slowest original path crossed binary64 arithmetic from operand B
to the result register (37.764 ns data path). At 50.4 MHz the worst
path still crossed that unit (32.465 ns). Setup failed at 21,760
endpoints. The build stops before bitstream generation on negative
slack. No extra pipeline stages or faster default clock were adopted.

With profile 0 the self-checking SD-backed paging simulation finished after 67,453,700
cycles at the default rate and 85,085,162 with the faster dividers.
Both had zero SDRAM model violations, 559 read hits, no chip reads
and 3,904 chip writes. The early request profile at 25.2 MHz finished
after 67,453,698 cycles. Profile 6 took 67,453,696 cycles with zero
SDRAM violations. The card model and firmware account for most
of this test. The RAM-only replay, including random response stalls,
took 68,039,543 clocks at the default rate and 73,482,533 with the
faster SDRAM settings. Neither simulation predicts a physical SD card's
latency. The failed route precludes a 50.4 MHz desktop result.

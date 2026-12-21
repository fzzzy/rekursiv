# Smalltalk on the emulator

Supply the 1983 Xerox Smalltalk-80 Version 2 `VirtualImage` file locally.
See [image conversion](smalltalk-image.md) for the exact checksum. Run from the
repository root on a Linux desktop. The default build includes an X11 and
Wayland frontend. The guest draws the display and handles its own events.

```sh
export REKURSIV_ST80_DIR="$PWD/artifacts/st80"
cargo run --release --locked -p rekursiv-emulator -- \
  --smalltalk "$REKURSIV_ST80_DIR/VirtualImage" --memory-words 16777216
```

Move the pointer, select the System Workspace, type a short expression and
open the yellow-button menu. Use the middle button or Alt with the left button.
Super with the left button emulates the blue button. Close the window to exit.

## Reproduce a frame

```sh
cargo run --release --locked -p rekursiv-emulator --no-default-features -- \
  --smalltalk "$REKURSIV_ST80_DIR/VirtualImage" --headless --steps 40000000 \
  --frame target/desktop.ppm
```

The headless clock advances deterministically. The window follows elapsed
time. The emulator reports host execution speed, which differs from simulated
or measured FPGA timing. Pass `--help` for tracing and breakpoint controls.
Use `--microcode microcode/workstation.uc` in a window to exercise the display
and input devices without an image.

For the saved-image regression, put the matching Xerox `trace2` alongside
`VirtualImage` and run `scripts/check-smalltalk-image.sh`. This compares the
first 499 bytecodes, reaches the first BitBlt dispatch, exercises drawing,
tests low-space collection and checks pointer movement and menu input. Some
tests deliberately use just 16 pager slots to force eviction and collection.

# Replaying the workstation

Point REKURSIV_ST80_DIR at the [pinned Xerox files](smalltalk-image.md).
Run from the repository root. Keep the reference directory between builds.
The two workloads start from separate cold boots.

```sh
replay() {
    cargo run --locked --release -p rekursiv-emulator --no-default-features \
        --example replay -- "$@"
}
replay interactive target/reference
replay idle target/quiet
# After a change
replay interactive target/candidate target/reference
replay idle target/candidate-quiet target/quiet
```

The example uses the board geometry and a deterministic device clock.
It checks the first 499 bytecodes against trace2. Each dispatch record holds
the 40-bit method reference in eight little-endian bytes, the one-based
guest IP in four, and one opcode. Count retired Dispatch instructions
outside collection, independently of the microcode entry address. The
Smalltalk interpreter uses unconditional dispatch. The image-free tests
exercise both guest execution and counter semantics.

```sh
cargo test --locked -p rekursiv-smalltalk --test execution
cargo test --locked -p rekursiv-emulator --test guest_counter
```

At zero-based decode 300,000 the pointer moves to (300,100). At 340,000
and every 50,000 through 790,000 an a-down/up pair enters the device.
Yellow goes down at 870,000 and up at 1,060,000. Stop after 1,200,000
dispatches. The pixels file contains the entire packed 640 by 480
monochrome display after each phase, before cursor composition. The
separate idle run has just startup and quiet phases. The optional third
argument checks both files byte for byte. A different instruction count
can change the device clock when events arrive. Investigate the first
divergence before comparing throughput. Keep traces local with the image.

Host time includes observation overhead. Response measures the interval
from event injection to the first successful BitBlt with changed display
contents. It is a proxy that includes unrelated drawing and excludes
scanout. The DRAM model uses fixed request costs at 25.2 MHz. It does
not simulate an SD card. Compare simulations separately, record routed
slack and utilization from Vivado, and on hardware read the one-second
[panel counters](../board/mega65/rtl/perf_counters.sv) alongside the
clock and firmware revision. Never infer SD latency from a host run.

At b0207f0 the interactive run retired 92,711,332 mutator and 525,414
collector instructions, with 1,683 successful BitBlts. Stopping after
Dispatch includes the two extra words after retiring the last decoded
fetch in the exploratory run. All 22 key transitions and one motion
reached the guest input conversion path. The estimate was 208.528
cycles per bytecode.

## Allocation

Starting at 52,136 on the 32,768-entry board pager reduced fetch
collisions from 437 to 9, backing writes from 4,722 to 128 words and
save commits from 436 to 13. Estimated cycles per bytecode fell to
208.229. Both replays matched every dispatch and frame. The board boot
generator emitted the same cursor. Physical SD latency is unmeasured.

## Sends and returns

On the allocator build, 235,270 lookups incurred 13,677 misses. The
common activation already knows SP minus arity in Q. Reusing it during
receiver selection and compacting SP while setting the index removes
three instructions per small activation. The operand clearing loops
already hide the decrement under a branch. On return the parking path
has already selected and checked the sender. Block homes still require
a separate reload. Headers remain live reads so edits are immediately
visible, including edits through aliases.

Together these changes reduce the interactive run from 92,711,215 to
91,397,835 retirements, 208.229 to 207.435 estimated cycles per bytecode,
and 4,490 to 4,479 control words. Both replay traces and frames match.

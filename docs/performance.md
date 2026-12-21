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
# Longer image-free matrix of capacity, memory and device checks
scripts/check-performance.sh
```

At zero-based decode 300,000 the pointer moves to (300,100). At 340,000
and every 50,000 through 790,000 an a-down/up pair enters the device.
Yellow goes down at 870,000 and up at 1,060,000. Stop after 1,200,000
dispatches. The pixels file contains the entire packed 640 by 480
monochrome display after each phase, before cursor composition. The
separate idle run has just startup and quiet phases. The optional third
argument checks both files byte for byte. Use distinct directories.
On a mismatch the example saves both observations and the label counts,
then prints the first differing record in each file. A different instruction count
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

## Review results

The interactive reference runs the b0207f0 interpreter. The candidate
uses 8b04bdc microcode. Both use the [pinned image](smalltalk-image.md),
SHA-256 cac3a2d9690e8353d9ccfd073b1199bd49b43b5989607032a06a185cd4f23a1c,
640 by 480, 8,388,608 words and 32,768 pager slots. Each row covers
1,200,000 bytecodes. The fixed run replays the clock sampled immediately
before the fill change. That build matched the original dispatch and
pixel files.

| Run | Mutator instructions | Collector instructions | Estimated cycles/bytecode | Device requests |
| --- | ---: | ---: | ---: | ---: |
| Interactive reference | 92,711,332 | 525,414 | 208.528 | 212,493 |
| Interactive fixed clock | 83,686,864 | 507,647 | 200.075 | 212,014 |
| Interactive normal clock | 83,692,113 | 507,774 | 200.102 | 212,018 |
| Idle reference | 85,811,204 | 438,083 | 202.451 | 120,613 |
| Idle normal clock | 78,831,261 | 429,418 | 196.223 | 120,134 |

Fixed-clock interactive and normal idle results matched their complete
reference traces. All three candidate runs matched their phase pixels.
With the normal clock the third key event first changes control flow at
dispatch 440,008. The reference enters method 0xa000000462 at IP 27,
opcode 105. The candidate enters 0xa000004602 at IP 9, opcode 112.
See the [clock check](#bitblt). A normal-clock run and a fixed-clock
run answer different questions.

For identical guest work, retired mutator instructions per bytecode
fell from 77.26 to 69.74. At the assumed 25.2 MHz, estimated throughput
rose from 120,847 to 125,953 bytecodes/s. The median response to the
ten letter events changed from 332,054 to 330,109 estimated clocks.
Menu press and release went from 588,788 and 423,063 to 546,914 and
420,951. The slowest letter still took 2,845,220 clocks. On the normal
clock the median was 265,386 and the slowest took 2,967,798. These
figures measure the next changed blit. They exclude scanout.

To reproduce the historical input timing on this branch, point
REKURSIV_ST80_DIR at an absolute path. Use the replay function above.
The first checkout adds only the driver to the original code. The
second checkout adds clock sampling to the last pre-fill interpreter.
Keep generated observations outside those checkouts.

```sh
root=$PWD
git worktree add --detach target/original 39bfdd8
git worktree add --detach target/timed 9c815c9
driver=crates/rekursiv-emulator/examples/replay.rs
git show "c2beed6:$driver" > "target/timed/$driver"
(cd target/original && replay interactive "$root/target/original-run")
(cd target/timed && replay interactive "$root/target/timed-run" "$root/target/original-run")
REPLAY_CLOCK=target/timed-run/clock replay interactive target/review target/original-run
```

The opt-in variants below are independent experiments. Measurements
are relative to the named intermediate builds. The default includes
the allocation cursor, send and return changes, fill loop, contiguous
patches and dispatch operands. Review physical timing separately in
[the board results](mega65.md#clock-experiment).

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

Each isolated run starts with the allocation cursor change. All
interactive traces and phase images matched with the recorded clock.
Both normal-clock workloads matched with the three changes together.

| Change | Control words | Mutator instructions | Estimated cycles/bytecode |
| --- | ---: | ---: | ---: |
| Cursor only | 4,490 | 92,711,215 | 208.229 |
| Copy small argument lists | 4,487 | 92,368,177 | 208.134 |
| Compact SP while clearing operands | 4,489 | 92,630,712 | 208.162 |
| Reuse sender and overlap return work | 4,483 | 91,821,376 | 207.597 |
| All three | 4,479 | 91,397,835 | 207.435 |

A separate trial on the final interpreter widened the 512-entry method
cache to four fields per entry. The fourth stored a 16-bit header guard
and the predecoded method flag above it. A hit still had to fetch the
live header and check the guard. A mismatch decoded the current header.
This also kept the existing flush and identity exchange behavior. Even
with no stale guards observed and identical traces and pixels, reads
rose by 235,226 and writes by 13,677. The variant needed 4,504 control
words, 84,474,159 retirements and 203.086 estimated cycles per bytecode
against 200.075. The branch keeps the three-field cache.

## BitBlt

Each run also writes a clock file with the milliseconds observed before
each decode. When traces differ, repeat the experiment with the original
clock samples. This diagnostic freezes time between samples. It supplies
no execution results and is separate from the normal clock measurement.

```sh
REPLAY_CLOCK=target/reference/clock replay interactive target/fixed target/reference
cargo test --locked --profile quick -p rekursiv-smalltalk --test sends -- \
    profile_bitblt_microcode --ignored --nocapture
```

For a 256 by 128 rule 3 fill, the draw phase fell from 51.94 to 12.57
instructions and 64.94 to 19.32 estimated cycles per 16-bit word.
Reads fell from 2,048 to 256 and writes stayed at 2,048. The halftone
fixture fell from 106,888 to 60,056 instructions. Aligned, shifted,
text and scrolling draw counts were unchanged. The profiler checks
guest pixels and registered display words against an independent oracle.

Under the normal clock the interactive run retired 84,285,807 words
at 200.597 estimated cycles per bytecode. Dispatch 440,008 first
differed after the key at 440,000, following opcode 188 in method
0xa000000462. The faster fill changes event timestamps. Replaying the
pre-fill clock restored all 1,200,000 dispatches and all phase pixels
at 84,280,738 retirements and 200.571 estimated cycles per bytecode.
All phase pixels matched under the normal clock too.

## SDRAM traffic

```sh
REPLAY_MEMORY=1 replay interactive target/traffic
board/mega65/sim/object_memory.sh target/traffic/memory
OPEN_ROW=1 board/mega65/sim/object_memory.sh target/traffic/memory
OPEN_ROW=1 board/mega65/sim/object_memory.sh
```

The memory file stores a big-endian 32-bit address per RAM request
with bit 31 set for writes, including collector traffic. The simulation
replays that order against the board cache and chip model with synthetic
data and random response stalls. It omits CPU gaps and SD latency.
A run ends on a physical write, a refresh, a nonconsecutive address or a
row boundary. The paging simulation reports the same counters in situ.
Page fills **write** RAM. Sequential chip reads can occur on dirty saves,
guest reads and during collection. OPEN_ROW keeps at most one row open
for the next demanded column. Only a completed miss fills the cache.
Writes and refresh close the row, and the last column auto-precharges.

The standard paging demo issued 559 RAM reads, all hits, and 3,904
physical writes. There was no chip read run to accelerate. See the
[clock trials](mega65.md#clock-experiment) for the SD-backed simulation.

The interactive replay issued 12,200,187 RAM requests. Of 6,514,051
reads, 6,074,959 hit the cache. The remaining 439,092 used 301,067
runs (1.46 words per run, maximum 13). Allowing open rows increased
total simulation cycles from 68,039,543 to 68,121,657, or 5.577 to
5.584 per request including driver gaps. Closing rows for intervening
writes costs more than the saved activations. Leave this experiment off.

## Resident memories

Set REKURSIV_NAM_WORDS and REKURSIV_STACK_WORDS for the entire build,
including boot file generation. The control store remains 8,192 words.
Defaults are 256 and 32. Powers of two through 4,096 and 1,024 are
supported independently. Keep both settings identical on the loading
and execution sides because stack depth changes the collector program.

```sh
export REKURSIV_NAM_WORDS=1024 REKURSIV_STACK_WORDS=64
cargo test --locked --profile quick -p rekursiv-emulator --test reconstruction
board/mega65/build.sh
```

The lockstep test boots the last NAM word, collects with a live reference
in the last evaluation slot, reloads the 24-bit control value, then
overwrites and fetches the last NAM word. Tested configurations include
256/32, 1024/64, 2048/32 and 4096/128. The simulation wrapper requests
combinational debug reads so it can inspect all stack slots between
edges. The board uses a registered monitor port shared with root reads.
At 4096/512, Vivado inferred five additional RAMB36 blocks for NAM,
two RAMB36 blocks and a RAMB18 for the two stacks. The entire design
used 344 of 365 tiles. The validity bits allow reset without clearing
the RAM arrays through hundreds of concurrent writes.

## Method bytes in NAM

With REKURSIV_NAM_WORDS=1024, set REKURSIV_PROFILE to a decimal
CompiledMethod oop (5164 in this image), demand, or object (default).
The same choice applies to the board boot generator. A window above
the dispatch table holds a predecoded opcode and its byte guard per
slot. The fixed profile preloads one whole method, including its
operands. Demand fills one byte on a miss with seven extra instructions
including WRNAM. The window uses half the configured NAM for cheap
power-of-two indexing. It needs at least 512 total words.

The key is the low guest IP bits plus the live byte. Equal opcodes at
the same offset can share a slot between methods. A tag check against
the live object stream on every fetch preserves faults and detects
edits, identity exchange and replacement even across suspended callers.
No method identity, object reference or lookup result lives in the window.
Operand bytes, including branch and send extensions, still come from the
stream. Specializing a multibyte instruction would require validating
each of those bytes as well. Hits reuse the normal operand table and
map in parallel. Cache flush and primitive fallback need no new state.

| Profile | Hits | Misses | Mutator instructions | Estimated cycles/bytecode |
| --- | ---: | ---: | ---: | ---: |
| Object | — | — | 83,686,864 | 200.075 |
| Fixed | 93,405 | 1,106,595 | 94,206,649 | 208.841 |
| Demand | 434,726 | 765,274 | 98,539,604 | 212.452 |

With the final dispatch operands, both 1K runs matched the entire interactive trace and phase pixels
with the recorded clock. Even a hit requires the original object read
and extra validation. No capacity makes this scheme a speedup. Whole
method residency estimates based solely on reuse omit those costs.
The guarded_nam test exercises stale bytes and collection without an image.

## Resident access experiments

These are replay estimates with the final dispatch table and the recorded clock.

The board build, board simulation and replay default to profile 6.
Set REKURSIV_MEMORY_PROFILE=0 for the original protocol and the
historical estimates above. Profile 6 combines profiles 1 and 2. For
profiles 1, 4 and 5 the same variable also selects the lockstep RTL.
The board memory tests use FAST_HITS=1 or WORD_CACHE=1 respectively.

| Profile | Change | Eligible events | Estimated cycles/bytecode |
| --- | --- | ---: | ---: |
| 0 | Baseline | — | 200.075 |
| 1 | Validate and offer unpaged resident RAM request together | 11,373,304 | 190.669 |
| 2 | Forward BRAM read hit | 6,071,393 | 195.015 |
| 3 | 32 physical words in distributed RAM | 1,699,748 | 198.658 |
| 4 | 32 recent pager entries for Fetch | 2,438,229 | 198.518 |
| 5 | Allow Fetch on a successful read completion | 18,165 | 200.060 |
| 6 | Early request and BRAM forwarding | 17,444,697 | 185.609 |

Profile 6 counts both events when an early read hits the cache.
The combined estimate saves 5.060 cycles per bytecode over profile 1.
It matched the full recorded-clock dispatch trace and all phase images.

The estimator discounts one clock on eligible events, accounting for
asynchronous overlap. Tags start cold. It omits collector accesses from
hit counts, clears tags at collection commit and conservatively drops
pager copies across transfers. In RTL every write to the pager port
invalidates the indexed copy. Full reference comparison precedes use.
Only a read can share its completion edge with Fetch. Its address comes
from the bus and validation runs after the prior state commits. Writes
still need the table port. Early issues hold the validated request
through stalls and defer all architectural effects to completion.

All six recorded-clock replays matched dispatches and pixels. On the
separate saturated RAM replay, forwarding took 66,463,922 clocks. The
32-word cache hit 1,675,726 times and took 67,593,656 clocks. A held
reply still uses the output register. Both passed the small conflicting
cache test with random stalls, dirty replacements and zero chip errors.

### Physical MEGA65 R6 baseline

On 21 December 2026 the R6 booted revision `ecc2202` with profile 0,
25.2 MHz, the 640 × 480 desktop and a fresh copy of the pinned image.
These are approximate one-second panel readings reported at the desktop.
The input sequence and sampling times were not recorded.

| Row | Counter | Observed per second |
| --- | --- | ---: |
| 0 | Smalltalk bytecode dispatches | 275,000 |
| 1 | Retired mutator microinstructions | 16,000,000 |
| 3 | Accepted OBJEKT commands | 10,300,000 |
| 5 | Collector cycles | Usually 0, with a reading around 47,000 |
| 6 | Backing store requests | 0 |

The rounded readings imply about 92 clocks, 58 mutator microinstructions
and 37 OBJEKT commands per bytecode. The 47,000-cycle reading represents
0.19% of one second. These counters cannot isolate memory stalls or tell
how many commands qualify for early issue. The interactive replay above
includes startup and drawing, so its average is a separate measurement.

The same board then booted profile 1 (`REKEARLY.COR`, version
`early-24eb186`) at 25.2 MHz with the same firmware and boot stream.
The third run used profile 6 (`REKBOTH.COR`, version `both-1b316f1`),
adding BRAM forwarding at the same clock. Both subsequent boots reused
the writable store.

| Desktop measurement | Original (0) | Early request (1) | Early request + forwarding (6) |
| --- | ---: | ---: | ---: |
| Bytecodes/s (row 0) | 275,000 | 300,000 | 320,000–330,000 |
| Mutator microinstructions/s (row 1) | 16 million | 17–18 million | 19–20 million |
| OBJEKT commands/s (row 3) | 10.3 million | 11.6 million | — |
| Clocks/bytecode | 91.6 | 84.0 | 76.4–78.8 |
| Mutator microinstructions/bytecode | 58.2 | 56.7–60.0 | 57.6–62.5 |
| OBJEKT commands/bytecode | 37.5 | 38.7 | — |

Profile 6 showed 7–10% higher throughput than profile 1 and 16–20%
higher throughput than the original. Its microinstructions per bytecode
range uses the extremes of the two reported counters because the samples
were unpaired. Guest activity and store state could also affect the comparison.

For an A/B comparison keep the clock, firmware, boot stream and starting
store identical. Hold RESTORE and record the same rows for several
one-second intervals after startup, then repeat while opening a menu.
Compare each activity separately across profiles 0 and 1.

## Leaf calls on LOGIK stacks

Set REKURSIV_PROFILE=leaf and REKURSIV_NAM_WORDS=1024. The extra NAM
entry selects a return handler while R0 retains the guest opcode. The
reference run reached thisContext 6,685 times, blockCopy 4,927 times
and the process switch check 2,489 times. These are conservative points
at which sharing or suspension is possible.

The experiment permits one unobservable frame. A zero-header method
must immediately return self, true, false or nil. The caller must have
a reusable small context parked already. All other callees take the
regular context path before executing any bytecode. A busy evaluation
stack or pending attention also forces that path. This covers blocks,
reflective and synthetic sends, observation, nested calls, primitive
failure and suspension without a second context representation for
the scheduler, debugger or BitBlt. ESTK slots 1 and 2 root the caller
method and receiver. CSTK slot 1 holds the caller IP, leaving slot 0
for the recycling count. Each stack starts and ends at depth zero.
The leaf_activation lockstep test collects inside the call and checks
the first allocated frame, a second call and a thisContext fallback.

Skipping even the first frame allocation saved 1,558 allocations but
diverged at dispatch 106,913 after a conditional branch, despite
identical phase pixels. Requiring an already parked frame preserves
allocation order and updates its inactive fields just like a return.
With the recorded clock, all dispatches and frames then matched. Of
116,533 activations, 3,443 used the stacks. The other 113,090 still used
guest contexts, including 25,535 allocations. Total allocations stayed
at 49,615. Field reads fell from 6,486,958 to 6,475,790 and writes from
4,927,117 to 4,906,459. With the final dispatch table, estimated cycles per bytecode fell
from 200.075 to 199.668, about 1.83 clocks saved per send across 266,682 sends.
Keep this narrow prototype opt-in. It does not spill a chain of live
stack frames or virtualize general Smalltalk contexts.

## Display registration and patching

Keep the bitmap object authoritative. Registration retains a Form, so
several Forms can alias one object and the same Form can acquire new
bits. The R6 frame holds packed 32-bit monochrome scanout groups,
up to 640 by 480. Guest fields are tagged words whose low 16 bits hold
pixels, with separate row padding. Even for a width divisible by 32
the board has no readback path to supply two independently writable
guest fields from one scanout group. Redirecting just writes would
lose ordinary reads through aliases, dirty saves, page reloads and
snapshot contents after movement or re-registration. The processor
cannot infer those relationships from a physical RAM address.

Instead, use one offset write per contiguous run of complete packed
rows. A sparse rectangle still seeks each row when it omits groups.
Read both halves of touched groups, mask the last partial group,
and retain full replacement for incompatible geometry. A patch cursor
advances only on an accepted data write. The normal publish operation
and separate cursor composition are unchanged.

Holding draw microcode and input times fixed, the desktop used 212,014
device requests instead of 212,493. Retirements fell by 6,233 and the
estimate went from 200.571 to 200.565 cycles per bytecode. Dispatches
and every phase image matched. This changes no board RAM or logic.
The emulator stages patches until publication. The R6 writes its visible
frame during upload, so tearing remains possible. Direct mapping stays
unimplemented and physical tearing has not been measured.

## Predecoding in the standard dispatch table

The 256 opcode entries can specialize the immutable part of an
instruction without per-method residency or an extra guard. Store
literal-send arity, the extended-send super flag, short branch offsets
and shifted high bytes of long branches as NAM operands. Read low
offset bytes and selector descriptors live. Unconditional backward
branches subtract the 1,024 bias before adding the extension.
The ordinary and guarded interpreters share the table.

After display coalescing this removed 17 control words and 587,641
retirements. The interactive run went from 200.565 to 200.075
estimated cycles per bytecode at 4,485 control words. The recorded
clock run retained all dispatches, inputs and pixels.

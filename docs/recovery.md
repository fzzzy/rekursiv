# Machine collection and allocation recovery

The RAM collector executes as LOGIK microcode, using NUMERIK and privileged OBJEKT controls.
Allocation or refill exhaustion enters the collector automatically, then retries the interrupted
command. A standalone `gc=Collect` instruction enters the same collector before exhaustion. The RTL
executes this path autonomously. The native emulator executes the same microcode against its Rust
maintenance datapath. Neither executor calls the graph-walking Rust collector used as a test oracle.

On p. 137 of *Rekursiv*, Harland's `tag` routine saves the object reference and component
index on the stacks before descending recursively. Here OBJEKT pushes a slot onto a work list
when it is first marked. LOGIK pops slots with `gc=Next`, so following a long chain takes constant
space on the processor stacks. The full collector retains unsaved changes to persistent objects and
copies survivors between two halves of RAM as in the book (pp. 135–139). Collection pauses the
running program. Reclaiming disk space is a separate problem.

## Loading and running

```rust
let image = Image::program(&instructions).with_ram_collector(128)?;
h.load_processor(&image)?;
h.start_processor(0)?;
```

`with_ram_collector` assembles 45 ordinary microinstructions at the supplied address and rejects
overlap with existing code. Root bounds come from the image's stack and control-store capacities.
The wrapper has 16 pager entries, 32 stack words, and 8192 control words. The collector does not
depend on the pager size. It uses NUMERIK registers R0–R4 for loop state; hardware preserves the
mutator's complete arithmetic state.

The loader sets `gc_enable_i` and `gc_entry_i` while halted. Keep these settings fixed throughout
execution and across subsequent collections. Enable collection before allocation begins, with
bootstrap bodies in the lower semispace. A later enable cannot convert an existing full-memory heap
automatically. Images without a collector retain the standalone OBJEKT testing contract and halt on
exhaustion.

```sh
cargo run --locked -p rekursiv-sim -- --example machine-gc \
  --request-delay 3 --memory-latency 7 --response-stall 5
cargo test --locked -p rekursiv-sim --test machine_gc
```

The example allocates seven 120-word objects and completes five collections and retries. It issues
no host maintenance commands.

## Entry, ownership, and return

An `OUT_OF_SPACE` response from Allocate or Fetch can enter collection. That response arrives before
body reservation and identity consumption for the failed attempt. Other errors remain terminal
processor faults. A request can trigger one collection before its retry; a second failure halts
instead of looping indefinitely.

`gc=Collect` requests collection with no pending allocation or refill. It requires an enabled
collector and cannot combine other control fields. Successful return retires the request once and
advances to its successor. Nested requests and requests without a collector are encoding faults. The
request adds no allocation reservation or transfer-class root. LOGIK holds `gc_explicit_o`
throughout collection so OBJEKT ignores stale transfer metadata.

LOGIK saves PC, UPCOR, mark, condition history, all sixteen arithmetic registers, Q, product, flags,
symbol, and the previous object result/status. It retains the failed request's operands and captured
branch condition. Stacks, pointers, APC, and the NAM/CSMAP pipeline remain frozen throughout
collection. Collector instructions cannot issue mutator commands, change those frozen structures,
halt, or enter a service break.

OBJEKT rejects mutator and host service requests while LOGIK owns collection. Any preceding transfer
has completed and both external channels are drained before collector memory access begins. The
collector uses a separate internal command port but shares the normal physical RAM channel. Every
request remains stable until acceptance and has one completion.

Recovery Return restores the saved processor context and retries the original instruction. The
original local effects retire only when that retry succeeds. On a collector error, LOGIK restores
the context and halts at the interrupted microaddress. `last_status_o` exposes the detailed object
or collector response; fault 4 denotes an object-operation error. An explicit processor restart can
try again after a device error.

## Roots and retention

A valid prepared address retains its referenced object through the slot retention flag, which Begin
acts on. This root does not change the ROOT index layout. Commit relocates the prepared physical
address with the pager entry. A failed collection leaves both unchanged. Before collection entry,
LOGIK drains any launched object command and publishes its successful result.

The ROOT control reads machine state directly. Its index layout is:

| Indices                   | Source                                                                                     |
| ------------------------- | ------------------------------------------------------------------------------------------ |
| 0–7                       | OBJEKT value registers                                                                     |
| 8–9                       | Selected reference and class, or zero when no selection exists                             |
| 10–13                     | Valid compact-class mappings                                                               |
| 14–15                     | Interrupted D bus and enabled expected-class operand                                       |
| 16–18                     | Frozen ESTKR, saved symbol, saved object result                                            |
| 19                        | Class returned by the interrupted refill metadata lookup                                   |
| 20 onward                 | Evaluation slots, with only `0..SP` contributing values                                    |
| After stack capacity      | Two words per control-store slot: literal and enabled expected-class constant              |
| After control-store roots | 32 explicit root words, initialized through boot space 3 and writable by mutator microcode |

Unwritten code and explicit-root slots read as zero. The loader writes all 32 explicit roots from
`Image::roots`. Mutator microcode can read a slot with `d=Root` or replace it with `ldroot`;
register A selects slots 0–31. A write publishes only at successful retirement. Collection freezes
these slots. A language runtime can also anchor a scanned root-table object there or in a value
register, then update its fields normally. Rust-local references are not machine roots. Indices,
control-stack entries, and NUMERIK registers are untagged numeric state. The representation cache
contributes no independent edge, so opaque data cannot acquire pointer semantics through that cache.

MARK accepts only complete, matching resident references. Raw words, compacts, nonresident
references, and pager collisions produce no mark and no backing-store request. Each marked object
contributes its class reference. Only scanned bodies contribute tagged field references.

Modified persistent objects are additional roots, including their resident descendants. A NEW entry
that acquired a backing record before a later transfer failure is also an additional root. OBJEKT
records successful victim saves in a separate per-slot persistence bit, even if the incoming
transfer later fails. A save also protects the resident class and scanned-body references named by
the record it streams. OBJEKT sets each target's persistence bit as the reference is sent, so a save
that later fails leaves its marks. Their NEW targets remain roots after the saved parent is evicted.
Protection persists until slot replacement, so obsolete or abandoned disk edges can conservatively
retain extra NEW objects. This prevents collection from losing unsaved descendants accessible
through a persistent object without traversing disk records during collection.

Tracing uses a work list held in OBJEKT. Begin marks and queues every slot whose retention flag is
set. The first Mark of a slot queues it; a later Mark of the same slot does nothing. Microcode takes
one queued slot at a time with Next, marks its class, and marks each word of a scanned body. Each
live object is traced once, and a cycle ends when it reaches an object that is already marked. The
list is a stack threaded through one link per pager slot, so its storage is bounded by pager
capacity. Unreachable new cycles and unrooted clean RAM copies are discarded. All backing records
remain unchanged, including records for discarded RAM copies.

## Semispaces and publication

Collection requires an even `MEMORY_WORDS` capacity of at least two words. The lower half is
initially active; allocation and refill share its bump cursor and limit. The other half is reserved
for copying. Address zero remains usable, and zero-size objects consume no body words. Every
published source body must lie within the active half before collection begins.

Marks, work-list links, staged bases, and copy-completion bits reside in OBJEKT hardware. They are
separate from persisted `cond`, NEW, and MOD flags. After tracing, microcode visits the marked slots
in ascending slot order with NextMarked, so the new layout does not depend on the order of tracing.
STAGE reserves a destination range for one marked object. Microcode issues a source read and
destination write for every body word. The datapath checks offsets and permits writes only after a
successful matching read, in ascending offset order. Zero-size objects complete staging without RAM
traffic.

COMMIT requires completed copies for all marked slots and room for the interrupted request. Once
admitted it cannot fail. It visits each pager slot in turn, moving a retained entry, a matching
selected snapshot, and a matching prepared address to the staged base. On the final edge it removes
unretained mappings and changes the allocator cursor and semispace. The mutator and the service port
stay excluded throughout, so no operation observes a partly relocated table. It preserves reference
identity, class, size, representation, NEW, MOD, and `cond`. The identity counter never decreases.

No source body or published entry changes before COMMIT. A tracing error, copy error, or
insufficient destination capacity leaves the original heap authoritative. Successful writes into the
unused half can remain after failure; they have no published mappings. A later collection overwrites
them. No host body snapshot, relocation plan, or rollback command is needed.

This first policy reports terminal exhaustion when retained bodies plus the request cannot fit in
one half. It does not implement the book's optional MEMFLUSH fallback or disk garbage collection.
Two semispaces therefore trade half the physical RAM capacity for failure-safe copying.

## Minor collections

Most collections are triggered by a full pager, long before the semispace runs out of words, and
most of what fills the pager is short-lived. A full collection nevertheless copies every live
object. The collector therefore tries a minor collection first.

An object is young if its body starts at or above the boundary: the allocation cursor at the last
commit. Allocation and refill both bump the cursor, so young means allocated or refilled since the
last collection; nothing per object records it. OBJEKT's write barrier sets a slot's remembered bit
when a mutator write stores a reference (tag `10`) into an old object. Only a NEW old object needs
this: a modified persistent one is already a retention root.

BeginMinor queues the same persistence and prepared-access roots as Begin, plus every remembered
old slot. Each queued object contributes its class and, for scanned objects, its fields. An old
stream owner can point to a young copy refilled since the last collection even without a write.
Mark treats other old objects as live without queuing them. The microcode skips the copy phase.
Commit keeps every entry in place
except the unmarked young ones, leaves the cursor and semispace unchanged, and moves the boundary up
to the cursor, so every survivor becomes old. Both kinds of commit clear the remembered bits.

A minor collection reclaims pager slots but no words: the bodies of the young objects it drops stay
below the cursor until a full collection. BeginMinor therefore declines, returning zero without
walking, when fewer than the pending request plus an eighth of a semispace of words remain free, and
the microcode then begins a full collection. It also declines for an explicit `gc=Collect`: a
runtime asks for collection to reclaim words, as the Smalltalk low-space check does. Unreachable old
objects also wait for a full collection.

A refilled object counts as young, so a minor collection can drop an unreachable clean copy; its
backing record remains and a later Fetch refills it. Exchange saves both objects and drops their
resident copies, so it never leaves an old identity naming a young body. A remembered bit can
outlive its object when the slot is reused, but every new occupant is young until the next commit,
which clears the bit.

## Machine collector inventory

The original work inventory is now implemented through these paths:

| Controls        | Implementation                                                                                                     |
| --------------- | ------------------------------------------------------------------------------------------------------------------ |
| GC01–GC03, GC18 | LOGIK exhaustion entry, saved continuation, register-sourced allocation size, semispace limit, and retry           |
| GC04–GC09       | OBJEKT resident-only full-reference marking, transient tags, slot enumeration, and retention flags                 |
| GC10–GC13       | Machine root ports, frozen mutator state, class/scanned-body tracing, and bounded pager passes                     |
| GC14–GC17       | Checked physical reads/writes, staged bases, completed-copy tracking, atomic publication, and RAM-only discard     |
| GC20            | Machine collection ownership excludes host and mutator commands                                                    |
| GC21            | Shared control encoding, assembler with label fixups, independent RAM-retention model, RTL tests, and build checks |
| GC19            | Optional standalone flush/save fallback remains unimplemented; exhaustion is explicit                              |

The [standalone microcode](../microcode/ram-collector.uc) controls tracing and copy loops. The
[assembler](assembler.md) resolves labels and encodes its control words. [LOGIK](../rtl/logik.sv)
owns entry, context preservation, and return. [OBJEKT's maintenance datapath](../rtl/objekt_gc.sv)
supplies the privileged operations. The [test model](../crates/rekursiv-model/src/ram_gc.rs) uses a
separate work-list traversal to predict retention and placement. It is not part of machine
execution.

Source evidence is chapter 8, pp. 135–139, and appendix 1, pp. 168–169, 177, 182, and 184. Chapter
7, p. 122 supplies the allocation-overflow call pattern. The project adapts that algorithm: repeated
passes replace recursion, dirty objects receive descendant closure, and publication waits for all
copies. Historical binary encodings and cycle-for-cycle control combinations are not required.
[Historical notes](history.md) distinguish evidence from implementation choices.

## Test-only host recovery utilities

The earlier `Harness::recover` and `execute_recovering` APIs remain for standalone OBJEKT regression
tests and Rust-sequenced examples. Their `Compact` mode packs resident bodies; `Collect` traces the
complete logical graph and can delete backing records. They use halted service commands under a
maintenance lock and retain host snapshots to resume failed overlapping relocations. Their semantics
differ from machine RAM collection. Neither API is called by the machine collector or the
`machine-gc` example. These utilities do not represent an auxiliary processor in the implemented
machine.

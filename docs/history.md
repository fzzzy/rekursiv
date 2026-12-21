# What was reconstructed?

David M. Harland's *REKURSIV: Object-Oriented Computer Architecture*
(Ellis Horwood, 1988) describes an architecture and gives examples of
microprogramming it. A description of a particular workstation can answer a
different question. For instance, the book describes a disk processor role.
Khan describes a Sun host performing that role for a HADES board. We use a
small RISC-V processor in the FPGA so the board can boot by itself.

| Topic | Harland's design | Evidence from installations | Reconstruction and how to check it |
| --- | --- | --- | --- |
| Processor | LOGIK, NUMERIK and OBJEKT, Fig. 1 and ch. 4 | Khan §1.4.2 describes HADES and its Sun host | Follow an allocation from [LOGIK](../rtl/logik.sv) into [OBJEKT](../rtl/objekt.sv) with the example in the README |
| Arithmetic | Sixteen 32-bit ALU registers, pp. 86–87 and 144 | Register implementation unconfirmed here | [NUMERIK](../rtl/numerik.sv) has sixteen 32-bit registers. The 40-bit values in object memory carry tags. HardFloat is an FPGA extension |
| Control | 128-bit microinstructions, pp. 59 and 188 | No original control-store image used | The [256-bit encoding](../rtl/rekursiv_control.svh) is local. Its `stack_address_t` is 24 bits. Fig. 1 labels the control stack as 40 bits wide while p. 153 suggests 24. That discrepancy remains open |
| Stacks | Address translation and limits, pp. 69–70 and 154–156 | Natanson ch. 3 describes a C compiler using stack storage | Two resident stacks start at zero. [Stack RTL](../rtl/logik_stacks.sv) checks bounds. Segmentation and demand paging of stacks remain open |
| Program memory | NAM and opcode mapping, pp. 65–67 | Pountain describes frequently executed instructions in fast memory and other code in objects | The [instruction store](../rtl/logik_store.sv) has a 256-word default. Smalltalk method bytes live in objects. The bytecode selects an entry for dispatch |
| Parameterized instructions | Harland pp. 87–88 and 193 describe register and literal substitution. Page 88 excludes triple substitution | Exact delivered control bits unknown | [SUBX example](../microcode/substitution.uc) uses R11 as a temporary. The ALU can take the substituted literal. Jump targets and service numbers stay fixed here |
| Instruction pipeline | Two operand buffers, pp. 65–66 and 77 | Bus-supplied dispatch details unresolved | [Fetch ahead](../microcode/ahead.uc) keeps the current operand until dispatch. This explicit schedule does not enforce the book’s minimum two cycles per instruction |
| Error handling | Harland p. 72 and the OBJEKT paper describe conditions that microcode can test | No board trace used | [Bad index](../microcode/bad-index.uc) handles a blocking component access. Other unhandled errors can still halt the processor |
| Storage | Recursive tracing and copying, pp. 135–139 | Khan describes the Sun paging over VME | [Collector microcode](../microcode/ram-collector.uc) scans roots. Board firmware implements an SD-backed [store](store-format.md) |
| Language | Stack and register instruction examples in chs. 5–6 | Khan wrote in Lingo | [Smalltalk-80](smalltalk-execution.md) is a demonstration written from the Smalltalk specifications for this machine |

### Resident memory

The machine uses 32 words per stack and 256 NAM words by default. Only
evaluation stack entries through SP, inclusive, supply stack roots to the
collector. The [runtime loader](../microcode/load-nam.uc) uses our own
`wrnam` control. The C chapter gives a reason to load code at run time,
but it does not establish this encoding. Stack offsets, recoverable limit
faults and paging of these memories remain open. Object paging is a
separate mechanism, exercised by the [board simulation](mega65.md).

## Workstation experiments

Harland separates NAM, evaluation storage and control storage. The
[capacity options](performance.md#resident-memories) change the depths
of resident arrays. The 40-bit evaluation words can hold references.
The 24-bit control words can hold a Smalltalk return IP. Neither an
original machine's memory size nor its stack paging policy follows
from the FPGA's block RAM use.

Pountain's 1988 account describes frequently used Smalltalk methods
in NAM. Our [method window](performance.md#method-bytes-in-nam) uses
a byte guard and a direct index. The selector cache, parked contexts,
[leaf convention](performance.md#leaf-calls-on-logik-stacks), operand
encoding and BitBlt loop all belong to this interpreter. The normal
interpreter can run without the optional window or leaf convention.
Both examples use public controls and ordinary OBJEKT requests.

The [board measurements](mega65.md#clock-experiment) concern this R6's
MMCM, memory controller and scanout device. The [workload](performance.md)
uses the Xerox image on our interpreter. Its cycle estimates and the
board's routed timing say nothing about elapsed time on HADES.

## Evidence to compare

- Harland and Bruno Beloff, [OBJEKT — a persistent object store with an
  integrated garbage collector](https://doi.org/10.1145/24714.24723), 1987.
- Dick Pountain, *Rekursiv: An Object-Oriented CPU*, BYTE, November 1988,
  pp. 341–349.
- Mohammed Khan, [The implementation of functional languages on an
  object-oriented architecture](https://rke.abertay.ac.uk/en/studentTheses/the-implementation-of-functional-languages-on-an-object-oriented-/),
  1993. Start with §1.4.2 for the installation.
- Natanson, *Database implementation on an object-oriented processor
  architecture*, ch. 3, for software available to a user.
- F. P. van Hamersveld, [The design of a microprocessor with an object
  oriented architecture](https://research.tue.nl/files/46864497/374655-1.pdf),
  1992. Treat proposals in this thesis separately from observations of Linn hardware.

For a correction, give the edition and page or describe the observed board,
then suggest a small program that would distinguish the interpretations.
Missing evidence in this comparison is an invitation to investigate.

### Configurable LOGIK memories

The resident stack capacities and NAM depth are reconstruction settings.
The larger builds use the same addressing rules, SP-inclusive root scan
and 40-bit evaluation values. The 24-bit control entries follow the
operations on p. 153 despite the wider label in Fig. 1. Increasing the
resident capacity does not implement segmented stack paging. NAM holds
raw operations, never the only copy of a live object reference. See the
[configuration checks](performance.md#resident-memories).

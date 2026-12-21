# Rekursiv — an FPGA reconstruction

In the 1980s, a Scottish hi-fi company set out to write better
software for its factory assembly line and ended up building its own
object oriented processor and computer architecture instead.

The company in question **Linn Products**, the people who made the
Sondek LP12 turntable. The processor was **Rekursiv**. Its designers
put much of the work of an object-oriented language into the machine
itself. You could ask the processor for the third field of an object
without knowing where in memory the object lived, or even whether it
was in memory at all.

This is my attempt to build that machine from David Harland’s 1988 book,
in SystemVerilog. It runs the 1983 Xerox **Smalltalk-80** desktop. You can
[try it in the emulator](docs/emulator.md), [build it for a MEGA65](docs/mega65.md)
or [run a small program](microcode/README.md#loading-and-running) without a board or a
Smalltalk image. If you have the book, here’s [where the reconstruction
differs](#where-the-reconstruction-differs).

## How a turntable manufacturer got into processor design

Linn wanted its computers to keep track of what went on in the factory,
from the stockroom to the production line. The team wrote **LINGO**, a
language with much in common with Smalltalk. It ran on the company’s VAXes,
but too slowly for what Linn had in mind. Founder Ivor Tiefenbrun decided
to fund a computer designed to run languages like LINGO. Dick Pountain
[tells the story in BYTE](https://www.researchgate.net/publication/243546728_Rekursiv_an_object-_oriented_cpu).

At Linn Smart Computing, Harland and his colleagues developed a custom
chipset. The chips went on a VME board called **HADES**, which plugged into
a Sun workstation. The Sun handled the disk side of a persistent object
store. To a program, an object could keep its identity through a move from
RAM to disk and back again.

<p align="center">
  <a href="https://www.computermuseum.org.uk/fixed_pages/rekursiv1.html"><img src="https://www.computermuseum.org.uk/fixed_pages/rekursiv1_files/image001.gif" height="224" alt="Linn’s original HADES VME board from the Jim Austin Computer Collection"></a>
  &nbsp;
  <a href="https://openlibrary.org/books/OL2044584M/REKURSIV"><img src="https://covers.openlibrary.org/b/olid/OL2044584M-L.jpg" height="224" alt="Cover of David M. Harland’s Rekursiv: Object-Oriented Computer Architecture"></a>
</p>

*The [HADES board](https://www.computermuseum.org.uk/fixed_pages/rekursiv1.html)
in the Jim Austin Computer Collection came from Hull University. Beside it
is [Harland’s book](https://openlibrary.org/books/OL2044584M/REKURSIV),
published by Ellis Horwood in 1988. Cover image from Open Library.*

Why “Rekursiv”? The programmer could define a language’s instruction set
in microcode, and the microcode could call itself recursively. In a
[1993 comp.arch conversation](https://groups.google.com/g/comp.arch/c/Rb08QH5Jsl0/m/QuwXBHQgF5kJ),
James Lothian describes what it was like to program the machine. A few
replies down, Andrew Thomas, who wrote microcode for it, recommends
Harland’s book and then warns that the garbage collector in it is wrong.

Generally that’s the sort of problem you run into when you try to
build a computer from a book. I’ve kept a [record of the evidence and
the gaps](docs/history.md).  If you used a Rekursiv (!), have a chip
databook or know of surviving software, I’d love to hear from you.

## From the book to a working Smalltalk

I had a description of the processor and no original Linn microcode to run
on it. What I did have was another unusually well documented machine.
Adele Goldberg and David Robson’s *Smalltalk-80: The Language and its
Implementation*, the “Blue Book”, describes the virtual machine in enough
detail to write [a Smalltalk interpreter in Rekursiv microcode](microcode/smalltalk/interpreter.uc).

<p align="center">
  <a href="docs/images/rekursiv-65.jpg"><img src="docs/images/rekursiv-65.jpg" width="410" alt="Smalltalk-80 System Browser on a monitor above the MEGA65 keyboard, with an Atari ST mouse"></a>
</p>

*Smalltalk-80 running standalone on my MEGA65 with an Atari ST mouse.
This photograph is from the original FPGA bring-up. The current sources
have been checked in simulation and still await a fresh run on the board.*

The [MEGA65](https://mega65.org/) is a modern recreation of the Commodore 65.
You can load a different computer into its FPGA. Here the MEGA65 supplies the
keyboard, mouse ports, video output, SDRAM and SD card.

## Run it on your computer

[The Rust emulator](docs/emulator.md) runs the same microcode as the FPGA.
Both the emulator and the [MEGA65 build](docs/mega65.md) use the 1983 Xerox
Smalltalk-80 Version 2 image. The repository doesn't include it. From the
repository root, download the distribution from the Internet Archive and
extract just the `VirtualImage` file.

```sh
mkdir -p artifacts/st80
curl -fsSL https://archive.org/download/smalltalk-80/image.tar.gz |
  tar -xz -C artifacts/st80 VirtualImage
```

If you already have a copy, check its [size and checksum](docs/smalltalk-image.md#selected-distribution)
and put it at `artifacts/st80/VirtualImage`. Then start the emulator.

```sh
cargo run --release --locked -p rekursiv-emulator -- \
  --smalltalk artifacts/st80/VirtualImage --memory-words 16777216
```

[![Smalltalk-80 in the emulator, browsing IdentityDictionary and its associationsDo: method](docs/images/st80.png)](docs/images/st80.png)

*The System Browser in the emulator. The figures in the window title
describe this particular host run.*

## Where the reconstruction differs

If you’re building your own Rekursiv from the book, here are the places
where I had to make a choice and where your machine might behave
differently from mine.

**Writing microcode.** Harland packs more than forty controls into a
128-bit word (pp. 59, 188). I didn’t have Linn’s assembler or a control
store dump to check an encoding against. The [assembler here](docs/assembler.md)
keeps his convention of writing the operations that happen together on
one line. I gave them [256 bits](rtl/rekursiv_control.svh), enough to
specify a complete 40-bit value and a branch address independently.
You can translate a routine from the book by hand. The resulting binary
is specific to this machine.

**Fetching the next instruction.** Harland’s pipeline takes at least two
cycles per language instruction (p. 88). Here the microprogram decides when
to fetch ahead and when to hand over to the next instruction. That makes
the order explicit even if a memory request takes several extra clocks.
In [this example](microcode/ahead.uc) the machine has already fetched 97
when it writes 41 to memory. Only the jump to the next handler makes 97
the current operand. The book’s cycle counts won’t necessarily carry over.

**How deep can a call go?** Harland describes keeping a segment of each
stack in memory and translating stack addresses (pp. 69–70, 154–156).
LOGIK [keeps both stacks resident](rtl/logik_stacks.sv), with 32 entries
each by default. Running off the end raises a fault. Smalltalk can still
nest calls much more deeply because it keeps each activation in a
[context object](microcode/smalltalk/interpreter.uc). OBJEKT can page
those objects, so the desktop works without a second pager for stacks.

There’s also a puzzle here. Figure 1 labels the control stack as 40 bits
wide. The detailed operations on page 153 describe 24-bit entries. I
followed page 153. The evaluation stack needs all 40 bits to hold an
object reference.

**Following a chain of objects.** On page 137, Harland’s `tag` routine
calls itself as it follows references. Even a linked list of 50 objects
could exhaust those 32 stack entries. Our [collector](microcode/ram-collector.uc)
keeps a [work list in OBJEKT](rtl/objekt_gc.sv), with one link per
resident object. It visits the objects in a loop. A full collection still
copies the survivors into the other half of RAM. When only the table of
resident objects is filling up, a [minor collection](docs/recovery.md#minor-collections)
can free entries without copying any bodies.

**Getting an object back from disk.** The book assigns this job to a disk
processor. On the HADES installation described by Mohammed Khan, the Sun
workstation did it. To let the MEGA65 boot on its own, I put a small
RISC-V processor in the same FPGA. It reads and writes objects in a
[single file on the SD card](docs/store-format.md).

The [historical notes](docs/history.md) compare the book, accounts from
people who used HADES and the choices in the RTL, with references for
each. I’d especially welcome evidence about that control stack.

## Explore further

- [Historical evidence and open questions](docs/history.md) compares the book,
  the delivered HADES systems and this implementation.
- [Workstation replay](docs/performance.md) measures startup, typing, menus and idle time.
- [Emulator and Smalltalk-80](docs/emulator.md) explains how to use a local
  Xerox Version 2 image, including a repeatable headless run.
- [MEGA65 R6](docs/mega65.md) covers board simulation, the SD card and hardware.
- [Microcode guide](microcode/README.md), [assembler](docs/assembler.md),
  [machine interface](docs/interface.md) and [recovery](docs/recovery.md)
  describe the programmer's model.
- [Checks](scripts/check.sh) run the image-free tests. See [Contributing](CONTRIBUTING.md)
  for how to suggest a correction or submit a change.

The repository contains no original Linn firmware, Xerox image or FPGA bitstream.

## Licence

The original software, firmware, microcode and documentation use the
[Apache License 2.0](LICENSE). The hardware design, test benches and
constraints use the [Solderpad Hardware License
2.1](LICENSES/SHL-2.1.txt), which also offers the option of Apache 2.0
alone. See [notices and credits](NOTICE.md) for third-party terms and
image sources.

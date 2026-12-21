# NUMERIK floating-point extension

NUMERIK executes binary32 and binary64 arithmetic in synthesizable RTL. The floating-point unit receives raw
numeric bits and returns a result plus exception flags. Smalltalk classes, primitive numbers,
allocation, and failure policy stay in [Xerox microcode](../microcode/smalltalk/floats.uc).
implementation uses
[Berkeley HardFloat Release 1](https://www.jhauser.us/arithmetic/HardFloat.html), distributed under
its BSD license. [Vendor provenance](../vendor/hardfloat/README.md) records the source archive,
checksum, specialization, and compatibility patch.

## Architectural operations

`alu=Float` selects the floating-point unit. The `fp` field selects the operation; R and S use the
existing NUMERIK operand sources. The result uses the existing register-B, Q, and evaluation-stack
ALU destinations. Operation numbers belong to NUMERIK, independently of any guest language.

| `fp`           | Encoding | R                       | S        | Result                                          |
| -------------- | -------: | ----------------------- | -------- | ----------------------------------------------- |
| `Add`          |        0 | binary32                | binary32 | R + S                                           |
| `Subtract`     |        1 | binary32                | binary32 | R - S                                           |
| `Multiply`     |        2 | binary32                | binary32 | R × S                                           |
| `Divide`       |        3 | binary32                | binary32 | R / S                                           |
| `Sqrt`         |        4 | binary32                | Ignored  | Square root of R                                |
| `Compare`      |        5 | binary32                | binary32 | One of: less=1, equal=2, greater=4, unordered=8 |
| `FromSigned`   |        6 | Signed 32-bit integer   | Ignored  | binary32                                        |
| `ToSigned`     |        7 | binary32                | Ignored  | Signed 32-bit integer                           |
| `FromUnsigned` |        8 | Unsigned 32-bit integer | Ignored  | binary32                                        |
| `ToUnsigned`   |        9 | binary32                | Ignored  | Unsigned 32-bit integer                         |

`precision=Binary64` selects the same operations at binary64 precision. Both operand selectors
must be `Register`, with even RA and RB. Operand A is `{R[RA+1], R[RA]}`; B uses the RB pair.
The full result retires into PRODUCT. Ordinary ALU destinations receive its low 32 bits.
`ProductLow` and `ProductHigh` transfer the result halves. Integer inputs and outputs remain 32 bits;
comparison and integer results zero-extend into PRODUCT. The default `precision=Binary32` preserves
the original operand sources and destinations.

```text
; Divide R3:R2 by R5:R4, then transfer the binary64 result.
ra=2, rb=4, alu=Float, precision=Binary64, fp=Divide
alu=ProductLow, rb=2, ldrb
alu=ProductHigh, rb=3, ldrb
```

Control bit 230 selects binary64. Collector recovery preserves PRODUCT, register pairs and FP flags.

`round` selects `NearestEven=0`, `TowardZero=1`, `Down=2`, `Up=3`, or `NearestAway=4`. The default
is nearest, ties to even. Both precisions support gradual underflow, signed zeros, infinities, and NaNs.
Tininess is detected after rounding. Arithmetic NaNs use canonical quiet encodings: `0x7fc00000`
for binary32 and `0x7ff8000000000000` for binary64.
Compare is quiet: any NaN produces unordered, but only a signaling NaN raises invalid.

Invalid integer conversion returns a saturated result. Negative overflow returns signed minimum or
unsigned zero. Positive overflow and NaN return the maximum integer for the selected signedness.
These result bits are deterministic; callers must still inspect the invalid flag.

`alu=FloatStatus` reads the exception register as an unsigned integer. Bits are:

| Bit | Meaning                                                         |
| --: | --------------------------------------------------------------- |
|   4 | Invalid operation, including an out-of-range integer conversion |
|   3 | Division by zero                                                |
|   2 | Floating-point overflow                                         |
|   1 | Underflow                                                       |
|   0 | Inexact                                                         |

Each retired Float operation replaces the exception register. The flags are not sticky. Integer
operations and FloatStatus reads leave it unchanged. Reset clears it; collection saves and restores
it with other NUMERIK state. The ordinary `flags` control still records integer zero/sign conditions
from the result bit pattern. It does not select floating-point exceptions.

For example, this sequence converts a Float bit pattern in R2 to a signed integer and reads its
exceptions:

```text
ra=2, alu=Float, fp=ToSigned, round=TowardZero, ldq
alu=FloatStatus, rb=4, ldrb
ra=4, s=Branch, brch=16, alu=And, flags
seq=ConditionalJump, cc=!Zero, brch=conversion_failed
```

Floating-point operation and rounding fields must be zero on other ALU operations. A Float
instruction cannot combine an OBJEKT command, device transaction, recovery operation, carry input,
destination shift, or compact-value construction. These combinations fail encoding checks before
execution. A separate instruction can construct a compact value after conversion and range checks.

## Completion and retirement

[numerik_fp32.sv](../rtl/numerik_fp32.sv) and [numerik_fp64.sv](../rtl/numerik_fp64.sv) use the same backend handshake:

| Channel  | Signals                                         | Contract                                                      |
| -------- | ----------------------------------------------- | ------------------------------------------------------------- |
| Request  | `valid_i`, `ready_o`, operation, rounding, A, B | Accept once on a rising edge with both handshake signals high |
| Response | `valid_o`, `ready_i`, result, exceptions        | Hold all response fields until accepted                       |
| Reset    | `rst_i`                                         | Cancel pending work and discard unconsumed responses          |

The backend accepts one operation at a time and latches all request fields. The portable
implementation registers operands and results. Division and square root share an iterative unit. No
architectural latency or throughput is promised. LOGIK enters `NUMERIC_WAIT` and retires the
instruction only when the result is valid. Register writes, stack effects, exception updates, and
sequencing occur once at retirement. A branch condition is captured before the wait, so an interrupt
transition cannot redirect a pending instruction.

The interface permits a device-specific backend. Any replacement must pass the same numerical,
handshake, reset, and retirement tests. Binary64 uses the same handshake in
[numerik_fp64.sv](../rtl/numerik_fp64.sv).

## Xerox Smalltalk-80 policy

Primitives 40–54 execute in the machine. Float objects retain their two 16-bit IEEE words behind the
language descriptor. Microcode checks Float class and representation, loads the words, executes
numeric operations, and allocates the result through OBJEKT. The collector sees tagged object
fields; it never needs to recognize floating-point numbers.

Guest Float primitive inputs must be finite. Invalid operation, division by zero, or floating-point
overflow causes primitive fallback with caller operands unchanged. Inexact and gradual-underflow
results are accepted. Truncation additionally checks the signed 15-bit SmallInteger range. Exponent
extraction normalizes subnormals in microcode and returns -1 for zero, matching the image's fallback
definition. Power-of-two scaling handles normal results through exponent adjustment and uses one FPU
multiplication for rounding into the subnormal range. Fractional part uses conversions and
subtraction when fractional bits exist; integral values return positive zero. No host arithmetic
result is used to complete these operations.

## Validation

```sh
cargo test --locked -p rekursiv-sim --test float --test float64 --test processor
cargo test --locked -p rekursiv-smalltalk --test sends
scripts/lint.sh
```

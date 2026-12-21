; A direct-mapped window indexed by the guest IP. R8 already points
; past the byte. Every NAM entry contains the opcode twice, as both
; dispatch opcode and guard. The normal stream supplies the live byte
; for validation, preserving all faults and advancing past the byte.
; A match works across methods, edits, become: and suspended callers.
; A miss either falls back or fills exactly one slot using WRNAM.
    ra=8, s=Branch, brch=WINDOW_MASK, alu=And, ldq
    r=Q, s=Branch, brch=256, alu=Add, ldq
    d=Q, apc=Bus
    fetch=Nam, d=0, ldvr, vr=4, ra=0, rb=13, ldrb
    d=Namarg, ra=0, s=Bus, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=nam_miss
nam_match:
    ; Map the validated cached opcode while reading the dispatch
    ; table's specialized operand. The map uses the OLD opcode.
    d=Register, ra=0, apc=Bus
    fetch=Both, d=0, ldvr, vr=3
    seq=Dispatch, d=0, ldvr, vr=5
nam_miss:
    d=DEMAND, r=Bus, flags
    seq=ConditionalJump, cc=Zero, brch=nam_fallback
    ; The upper byte is at most 63. No reference can be synthesized.
    ra=0, shift=Right, rb=1, ldrb
    ra=1, shift=Right, rb=1, ldrb
    ra=0, s=Branch, brch=30, alu=Rotate, ldq
    r=Q, s=Bus, d=0xc0000000, alu=And, ldq
    r=Q, s=Register, rb=0, alu=Or, ldq
    d=Register, ra=1, r=Q, estk=Wide
    d=Estk, wrnam, apc=Increment
nam_fallback:
    d=Register, ra=0, apc=Bus

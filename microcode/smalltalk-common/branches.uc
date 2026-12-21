; Short offsets are (opcode & 7)+1. Long unconditional offsets are
; ((opcode & 7)-4)*256+extension, allowing backward branches. Conditional long
; offsets are (opcode & 3)*256+extension; all are relative to advanced IP.
;
short_jump:
    d=Namarg, r=Bus, rb=1, ldrb, seq=Jump, brch=apply_jump
short_conditional:
    d=Namarg, r=Bus, rb=1, ldrb, seq=Jump, brch=conditional
; NAM holds the unsigned high part already shifted left by eight.
; Subtract the bias only for unconditional jumps. Read the low byte
; through the normal stream so bounds, faults and mutations still apply.
long_jump:
    d=Namarg, r=Bus, s=Branch, brch=1024, alu=Sub, cin=One, rb=1, ldrb
    d=long_decoded, r=Bus, rb=7, ldrb, seq=Jump, brch=fetch_byte
long_decoded:
    ra=0, rb=1, alu=Add, ldrb, seq=Jump, brch=apply_jump
long_conditional:
    d=Namarg, r=Bus, rb=1, ldrb
    d=long_cond_decoded, r=Bus, rb=7, ldrb, seq=Jump, brch=fetch_byte
long_cond_decoded:
    ra=0, rb=1, alu=Add, ldrb
; peek leaves selected caller/top slot intact. Only full TRUE/FALSE identities
; are accepted. A non-Boolean sends the profile's mustBeBoolean selector without popping.
conditional:
    d=condition_value, r=Bus, rb=6, ldrb, seq=Jump, brch=peek
condition_value:
    d=TRUE, seq=ConditionalJump, cc=Symbol, brch=condition_true
    d=FALSE, seq=ConditionalJump, cc=!Symbol, brch=boolean_failure
    ra=13, s=Branch, brch=168, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=Sign, brch=take_conditional
    ra=13, s=Branch, brch=172, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Sign, brch=take_conditional
    seq=Jump, brch=skip_conditional
condition_true:
    ra=13, s=Branch, brch=168, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=Sign, brch=skip_conditional
    ra=13, s=Branch, brch=172, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=Sign, brch=take_conditional
skip_conditional:
    d=0, r=Bus, rb=1, ldrb
take_conditional:
    d=NIL, mem=Write
    ra=9, s=Branch, brch=1, alu=Sub, cin=One, rb=9, ldrb
apply_jump:
    ; Jump, and re-aim the bytecode stream at the new IP.
    ra=1, rb=8, alu=Add, ldrb, read=Vr, vr=1
    ra=8, rb=10, alu=Sub, cin=One, ldq
    d=Object, page=Fetch
    d=Q, idx=Load, prepare, stream, seq=Jump, brch=boundary

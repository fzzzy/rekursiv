push_receiver:
    read=Vr, vr=2
    d=Object, ldsym, seq=Jump, brch=push
push_true:
    d=TRUE, ldsym, seq=Jump, brch=push
push_false:
    d=FALSE, ldsym, seq=Jump, brch=push
push_nil:
    d=NIL, ldsym, seq=Jump, brch=push
push_integer:
    ra=13, s=Branch, brch=117, alu=Sub, cin=One, estk=Compact, compact=2
    d=Estk, ldsym, seq=Jump, brch=push
push_context:
    ; The guest now holds the active context: no existing frame is recyclable.
    d=0, cstk=Bus
    read=Vr, vr=0
    d=Object, ldsym, seq=Jump, brch=push
duplicate:
    d=push, r=Bus, rb=6, ldrb, seq=Jump, brch=peek

; Peek preserves SP and returns its tagged value in SYMBOL. Push consumes
; SYMBOL. Pop clears the dead slot before reducing SP, keeping tracing precise.
; Neither checks SP against the frame: pushing past the context's end fails
; OBJEKT's bounds check, and only malformed bytecode pops below the floor.
peek:
    read=Vr, vr=0, ra=9, s=Branch, brch=CTX_STACK, alu=Add, ldq
    d=Object, page=Fetch
    d=Q, idx=Load
    mem=Read
    d=Object, ldsym
    d=Register, ra=6, seq=Bus
push:
    ra=9, s=Branch, brch=1, alu=Add, rb=9, ldrb, read=Vr, vr=0
    d=Object, page=Fetch, ra=9, s=Branch, brch=CTX_STACK, alu=Add, ldq
    d=Q, idx=Load
    d=Symbol, mem=Write, seq=Jump, brch=boundary
pop:
    d=pop_value, r=Bus, rb=6, ldrb, seq=Jump, brch=peek
pop_value:
    d=NIL, mem=Write, ra=9, s=Branch, brch=1, alu=Sub, cin=One, rb=9, ldrb
    seq=Jump, brch=boundary

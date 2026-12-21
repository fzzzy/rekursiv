; Only an ordinary, zero-argument method with no literals, temporaries
; or primitive and an immediate return can run without a guest context.
; All other callees materialize before their first bytecode. In particular
; a block, a reflective send or a pending process switch may own ESTK.
    ra=5, flags
    ra=13, flags, seq=ConditionalJump, cc=!Zero, brch=activate
    d=Sp, r=Bus, flags, seq=ConditionalJump, cc=Zero, brch=activate
    read=Size, seq=ConditionalJump, cc=!Zero, brch=activate
    d=Object, r=Bus, s=Branch, brch=3, alu=Sub, cin=One, flags
    d=3, idx=Load, seq=ConditionalJump, cc=Sign, brch=activate
    mem=Read
    d=Object, r=Bus, rb=0, ldrb
    ra=0, s=Bus, d=0xfffffffc, alu=And, ldq
    r=Q, s=Branch, brch=120, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=activate
    ; Preserve allocation order. Only use an existing small frame
    ; parked on a MethodContext caller. The regular path handles a
    ; first activation, a different frame size and a BlockContext.
    read=Vr, vr=0
    d=Object, page=Fetch
    read=Type
    d=0xa00000000b, ldsym
    d=Object, seq=ConditionalJump, cc=!Symbol, brch=activate
    d=6, idx=Load
    mem=Read
    d=NIL, ldsym
    d=Object, seq=ConditionalJump, cc=Symbol, brch=activate
    d=Object, page=Fetch
    read=Size
    d=Object, r=Bus, s=Branch, brch=19, alu=Sub, cin=One, flags
    read=Type, seq=ConditionalJump, cc=!Zero, brch=activate
    d=0xa00000000b, ldsym
    d=Object, seq=ConditionalJump, cc=!Symbol, brch=activate
    seq=ConditionalJump, cc=Attention, brch=activate
    ; Leave the same inactive SP, method and receiver as return_park.
    ; The parked sender and IP remain nil throughout this leaf.
    d=4, idx=Load, ra=1, estk=Compact, compact=2
    d=Estk, mem=Write, idx=Increment
    read=Vr, vr=7
    d=Object, mem=Write
    d=7, idx=Load, read=Vr, vr=6
    d=Object, mem=Write
leaf_enter:
    ; Slot zero holds the context recycling count on CSTK. Save only
    ; the caller IP on CSTK. Both tagged values are in the live range
    ; of ESTK. The caller's byte stream stays aimed at the next byte.
    d=1, sp=Bus, esp=Sp, csp=Bus, read=Vr, vr=1
    d=Object, estk=Bus
    d=Register, ra=8, cstk=Bus, read=Vr, vr=7
    d=Object, ldvr, vr=1
    d=2, sp=Bus, esp=Sp, read=Vr, vr=6
    d=Object, estk=Bus
    d=4, r=Bus, rb=8, ldrb
    d=256, apc=Bus, seq=Jump, brch=decoded

.nam 256, 256, 0
.map 256, leaf_return
leaf_return:
    estk=Read, ra=0, s=Branch, brch=120, alu=Sub, cin=One, flags
    d=Estk, ldvr, vr=5, seq=ConditionalJump, cc=Zero, brch=leaf_resume
    ra=0, s=Branch, brch=121, alu=Sub, cin=One, flags
    d=TRUE, ldvr, vr=5, seq=ConditionalJump, cc=Zero, brch=leaf_resume
    ra=0, s=Branch, brch=122, alu=Sub, cin=One, flags
    d=FALSE, ldvr, vr=5, seq=ConditionalJump, cc=Zero, brch=leaf_resume
    d=NIL, ldvr, vr=5
leaf_resume:
    d=1, esp=Bus, cstk=Read
    d=Cstk, r=Bus, rb=8, ldrb, csp=Decrement, estk=Read
    d=Estk, ldvr, vr=1, cstk=Read
    d=0, sp=Bus, esp=Bus
    d=0, estk=Bus, seq=Jump, brch=send_result_quick

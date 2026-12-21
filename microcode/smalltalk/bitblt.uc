; Execution phases and continuation contracts:
;   primitive_bitblt/bb_fields  save caller, decode fourteen receiver fields;
;   bb_form                    validate Form metadata and bitmap extent;
;   bb_clip                    intersect x then y intervals; empty => success;
;   bb_preflight_done          choose direct pass 1 or alias snapshot pass 2;
;   bb_pass_start              traverse the rectangle for the chosen pass;
;   bb_staged/bb_merge_word    merge saved sources after alias snapshot;
;   bb_refresh                 patch matching registrations or replace frame;
;   bb_success/bb_failed       restore IP/SP and release private frame roots.
;
; The Boolean dispatch is address arithmetic: bb_rule0 + 3*rule. Each rule MUST
; occupy exactly three instructions; seq=Continue lines are intentional padding.
; Inputs there are R2 source, R3 old destination; Q returns the combined word.
; The edge mask then merges only covered pixels before a prepared launched write.
;
; During traversal R8/R9 are row/word counters (caller values are saved),
; R10 scratch cursor, R11 destination component or source column, R12 aligned
; source, R13 shift/rule address, R14 halftone row. Helpers reuse R2..R7; their
; local contracts below specify continuations. Frame slot21 is reused after
; drawing to root destination bits while refresh repurposes VR3/VR4.
;
; Failures before drawing restore the original primitive call via bb_failed.
; Once destination writes have completed, invalid refresh metadata must halt
; through bad_state: guest fallback could otherwise repeat a destructive rule.
; See ../../docs/smalltalk-primitives.md#bitblt for the Boolean truth table and
; ../README.md for the frame slot map and formulas used in traversal.
;
; BitBlt primitive 96. All decoding, clipping, source staging, Boolean
; operations and device refresh execute here. OBJEKT has no Form knowledge.
;
; ESTK is a private rooted frame during this primitive (SP=31). Slot 0 is
; validation scratch. 1..3 Forms; 4 rule; 5..14 the ten rectangle fields;
; 15/16 destination/source strides; 17..20 Form dimensions; 21 staged source;
; 22 words/row; 23 first destination word; 24 pass (2 snapshot,
; 5/6/7 fill or draw forward/bottom-up/right-to-left); 25/26 edge masks;
; 27/28 saved IP/SP; 29 failure continuation; 30 Form validation continuation;
; 31 staged word count. VR0..2 retain caller state, VR6 receiver, VR7 method.
; VR3/4/5 hold destination/source/halftone bitmaps. No reference lives solely
; in a numeric register. Every refill can page or enter the same collector.
; After clipping, slot0 caches source alignment, slot4 the rule address, and
; slot9 the signed first source column. Refresh may reuse these dead caches.
;
; Form and header validation precede destination writes. Pixel words are not
; checked one by one: every writer of a word object stores 16-bit values. A
; word with other bits set draws as its low 16 bits instead of failing: source
; words are masked before they share a window, and the rules are bitwise, so
; destination and halftone bits above the pixels never reach a pixel. Disjoint
; bitmaps copy directly without allocating. A source or halftone alias uses
; a temporary opaque object, so overlap never reads an overwritten source.
; Empty rectangles need neither allocation nor publication. Input fields and
; Forms stay unchanged. Execution is single-mutator: paging and collection
; can occur between passes, but no guest process can mutate the checked words.
; Entry: VR6 BitBlt receiver, VR7 primitive method, R1 arity, R8/R9 caller
; IP/SP, R15 fallback continuation. Success returns VR6 unchanged; failure
; restores caller state before executing the original method fallback.
primitive_bitblt:
    ra=1, flags
    seq=ConditionalJump, cc=!Zero, brch=primitive_failed
    d=27, esp=Bus
    ra=8, estk=Alu
    d=28, esp=Bus
    ra=9, estk=Alu
    d=29, esp=Bus
    ra=15, estk=Alu
    d=bb_failed, r=Bus, rb=15, ldrb
    d=31, sp=Bus
    d=0, esp=Bus
    read=Vr, vr=6
    d=Object, ldsym
    d=SymbolHigh, r=Bus, s=Branch, brch=192, alu=And, rb=6, ldrb
    ra=6, s=Branch, brch=128, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_invalid
    d=Symbol, page=Fetch
    read=Size
    d=Object, r=Bus, s=Branch, brch=15, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Carry, brch=bb_invalid
    read=Representation
    d=Object, r=Bus, s=Branch, brch=7, alu=And, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_invalid
    d=2, idx=Load
    mem=Read
    d=1, esp=Bus
    d=Object, estk=Bus
    d=3, idx=Load
    mem=Read
    d=2, esp=Bus
    d=Object, estk=Bus
    d=4, idx=Load
    mem=Read
    d=3, esp=Bus
    d=Object, estk=Bus
    ; Decode the eleven numeric fields with one loop. R0 names their frame
    ; slot; the corresponding receiver component is R0+1. Numeric registers
    ; retain sign-extended payloads, and the frame retains the original tags.
    d=4, r=Bus, rb=0, ldrb
bb_fields:
    ra=0, s=Branch, brch=1, alu=Add, ldq
    d=Q, idx=Load
    mem=Read
    d=0, esp=Bus
    d=Object, ldsym, r=Bus, rb=2, ldrb, estk=Compact, compact=2
    d=Estk, seq=ConditionalJump, cc=!Symbol, brch=bb_invalid
    ra=2, s=Bus, d=16384, alu=Add, rb=3, ldrb
    ra=3, s=Bus, d=0xffff8000, alu=And, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_invalid
    d=Register, ra=0, esp=Bus
    d=Object, estk=Bus
    ra=0, s=Branch, brch=1, alu=Add, rb=0, ldrb
    ra=0, s=Branch, brch=15, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_fields
    d=4, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    ra=2, s=Branch, brch=15, alu=SubReverse, cin=One, flags
    seq=ConditionalJump, cc=!Carry, brch=bb_invalid
    d=1, esp=Bus
    estk=Read
    d=Estk, ldvr, vr=3
    d=bb_dest_ready, r=Bus, rb=7, ldrb, seq=Jump, brch=bb_form
bb_dest_ready:
    d=Object, ldvr, vr=3
    d=15, esp=Bus
    ra=4, estk=Alu
    d=17, esp=Bus
    ra=2, estk=Alu
    d=18, esp=Bus
    ra=3, estk=Alu
    d=2, esp=Bus
    estk=Read
    d=Estk, ldvr, vr=4
    d=NIL, ldsym
    read=Vr, vr=4
    d=Object, seq=ConditionalJump, cc=Symbol, brch=bb_no_source
    d=Object, ldvr, vr=3
    d=bb_source_ready, r=Bus, rb=7, ldrb, seq=Jump, brch=bb_form
bb_source_ready:
    d=Object, ldvr, vr=4
    d=16, esp=Bus
    ra=4, estk=Alu
    d=19, esp=Bus
    ra=2, estk=Alu
    d=20, esp=Bus
    ra=3, estk=Alu
bb_no_source:
    d=3, esp=Bus
    estk=Read
    d=Estk, ldvr, vr=5
    d=NIL, ldsym
    read=Vr, vr=5
    d=Object, seq=ConditionalJump, cc=Symbol, brch=bb_forms_ready
    d=Object, ldvr, vr=3
    d=bb_halftone_ready, r=Bus, rb=7, ldrb, seq=Jump, brch=bb_form
bb_halftone_ready:
    d=Object, ldvr, vr=5
    ra=2, s=Branch, brch=16, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_invalid
    ra=3, s=Branch, brch=16, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_invalid
; Validation reused VR3. Resolve the destination bitmap again before clipping.
bb_forms_ready:
    d=1, esp=Bus
    estk=Read
    d=Estk, ldvr, vr=3
    d=2, idx=Load, read=Vr, vr=3
    d=Object, page=Fetch
    mem=Read
    d=Object, ldvr, vr=3
    d=0, r=Bus, rb=0, ldrb
    d=bb_clip_y, r=Bus, rb=7, ldrb, seq=Jump, brch=bb_clip
bb_clip_y:
    d=1, r=Bus, rb=0, ldrb
    d=bb_clipped, r=Bus, rb=7, ldrb, seq=Jump, brch=bb_clip
; Destination words span floor(dx/16)..ceil((dx+width)/16). Edge masks
; select only covered pixels; the final physical word may contain padding.
bb_clipped:
    d=5, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    d=7, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=3, ldrb
    ra=2, s=Branch, brch=28, alu=Rotate, rb=4, ldrb
    ra=4, s=Branch, brch=2047, alu=And, rb=4, ldrb
    d=23, esp=Bus
    ra=4, estk=Alu
    ra=2, rb=3, alu=Add, ldq
    r=Q, s=Branch, brch=15, alu=Add, rb=6, ldrb
    ra=6, s=Branch, brch=28, alu=Rotate, rb=6, ldrb
    ra=6, s=Branch, brch=2047, alu=And, rb=6, ldrb
    ra=6, rb=4, alu=Sub, cin=One, ldq
    r=Q, rb=6, ldrb
    d=22, esp=Bus
    ra=6, estk=Alu
    ra=2, s=Branch, brch=15, alu=And, rb=4, ldrb
    ra=4, s=Branch, brch=32, alu=SubReverse, cin=One, rb=4, ldrb
    d=65535, r=Bus, s=Register, rb=4, alu=Rotate, ldq
    r=Q, s=Bus, d=65535, alu=And, rb=4, ldrb
    d=25, esp=Bus
    ra=4, estk=Alu
    ra=2, rb=3, alu=Add, ldq
    r=Q, s=Branch, brch=15, alu=And, rb=4, ldrb, flags
    seq=ConditionalJump, cc=Zero, brch=bb_last_full
    ra=4, s=Branch, brch=16, alu=SubReverse, cin=One, rb=4, ldrb
    d=65535, r=Bus, s=Register, rb=4, alu=Rotate, ldq
    r=Q, s=Bus, d=65535, alu=And, rb=4, ldrb
    seq=Jump, brch=bb_mask_ready
bb_last_full:
    d=65535, r=Bus, rb=4, ldrb
bb_mask_ready:
    d=26, esp=Bus
    ra=4, estk=Alu
    d=8, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    ra=2, rb=6, alu=MultiplyUnsigned
    alu=ProductLow, rb=2, ldrb
    d=31, esp=Bus
    ra=2, estk=Alu
    ; Clipping is finished. Cache the rule target and horizontal source
    ; mapping once for all rows/passes. Slot 0 is no longer validation scratch;
    ; slot 9 no longer needs the original source x. Both survive paging/GC.
    d=4, esp=Bus
    estk=Read
    d=Estk, r=Bus, s=Branch, brch=3, alu=MultiplyUnsigned
    alu=ProductLow, rb=13, ldrb
    ra=13, s=Bus, d=bb_rule0, alu=Add, ldq
    r=Q, estk=Alu
    d=23, esp=Bus
    estk=Read
    d=Estk, r=Bus, s=Branch, brch=4, alu=Rotate, rb=2, ldrb
    d=5, esp=Bus
    estk=Read
    ra=2, s=Bus, d=Estk, alu=Sub, cin=One, rb=2, ldrb
    d=9, esp=Bus
    estk=Read
    ra=2, s=Bus, d=Estk, alu=Add, rb=2, ldrb
    ; source pixel at first destination word = 16*floor(dx/16)-dx+sx.
    ; Arithmetic shifts preserve negative edge columns; the source helper
    ; supplies zero for out-of-row words exactly as in the general path.
    ra=2, s=Branch, brch=15, alu=And, rb=3, ldrb
    ra=2, shift=ArithmeticRight, rb=2, ldrb
    ra=2, shift=ArithmeticRight, rb=2, ldrb
    ra=2, shift=ArithmeticRight, rb=2, ldrb
    ra=2, shift=ArithmeticRight, estk=Alu
    d=0, esp=Bus
    ra=3, estk=Alu
    ; Only hazardous aliases need a snapshot.
    seq=Jump, brch=bb_preflight_done
bb_pass_start:
    d=0, r=Bus, rb=8, ldrb
    d=2, r=Bus, rb=10, ldrb
bb_stage_row:
    ; Snapshot only the source. Destination addressing waits for merge.
    d=10, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    ra=8, rb=2, alu=Add, ldq, ldrb
    d=16, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=3, ldrb
    ra=2, rb=3, alu=MultiplyUnsigned
    alu=ProductLow, rb=1, ldrb
    d=0, r=Bus, rb=9, ldrb
    d=6, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    ra=2, rb=8, alu=Add, ldq
    r=Q, s=Branch, brch=15, alu=And, rb=2, ldrb
    ra=2, s=Branch, brch=2, alu=Add, rb=2, ldrb
    d=65535, r=Bus, rb=14, ldrb
    d=NIL, ldsym
    read=Vr, vr=5
    d=Object, seq=ConditionalJump, cc=Symbol, brch=bb_stage_word
    d=Object, page=Fetch
    d=Register, ra=2, idx=Load
    mem=Read
    d=Object, r=Bus, rb=14, ldrb
bb_stage_word:
    d=65535, r=Bus, rb=12, ldrb
    d=NIL, ldsym
    read=Vr, vr=4
    d=Object, seq=ConditionalJump, cc=Symbol, brch=bb_stage_mask
    d=Object, page=Fetch
    d=9, esp=Bus
    estk=Read
    ra=9, s=Bus, d=Estk, alu=Add, rb=11, ldrb
    d=0, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=13, ldrb
    d=16, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=3, ldrb
    ra=1, rb=6, ldrb
    d=bb_source_first, r=Bus, rb=7, ldrb, seq=Jump, brch=bb_source_word
; Assemble two adjacent source words into a 32-bit window. Rotate by
; sourceX mod 16, then select its high half. Out-of-row words are zero;
; clipping and edge masks ensure those extra bits never affect the result.
bb_source_first:
    ra=2, s=Branch, brch=16, alu=Rotate, rb=12, ldrb
    ra=11, s=Branch, brch=1, alu=Add, rb=11, ldrb
    d=bb_source_second, r=Bus, rb=7, ldrb, seq=Jump, brch=bb_source_word
bb_source_second:
    ra=2, rb=12, alu=Or, ldq, ldrb
    ra=12, rb=13, alu=Rotate, ldq
    r=Q, s=Branch, brch=16, alu=Rotate, rb=12, ldrb
    ra=12, s=Bus, d=65535, alu=And, rb=12, ldrb
bb_stage_mask:
    ra=14, rb=12, alu=And, ldq, ldrb
bb_stage_store:
    d=21, esp=Bus
    estk=Read
    d=Estk, ldvr, vr=3
    read=Vr, vr=3
    d=Object, page=Fetch
    d=Register, ra=10, idx=Load
    d=Register, ra=12, mem=Write
bb_stage_next:
    ra=10, s=Branch, brch=1, alu=Add, rb=10, ldrb
    ra=9, s=Branch, brch=1, alu=Add, rb=9, ldrb
    d=22, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    ra=9, rb=2, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_stage_word
    ra=8, s=Branch, brch=1, alu=Add, rb=8, ldrb
    d=8, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    ra=8, rb=2, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_stage_row
    seq=Jump, brch=bb_staged
bb_preflight_done:
    ; Compare storage identities, not Form identities. A halftone sharing the
    ; destination's storage, or a source sharing it with a different stride,
    ; is staged through a temporary object (pass 2). A copy without a source
    ; uses the fill loop. Every other copy uses the draw loop
    ; below, in an order that needs no staging (passes 5, 6 and 7).
    read=Vr, vr=3
    d=Object, ldsym
    read=Vr, vr=5
    d=Object, seq=ConditionalJump, cc=Symbol, brch=bb_stage_allocate
    d=NIL, ldsym
    read=Vr, vr=4
    d=Object, seq=ConditionalJump, cc=Symbol, brch=bb_general_direct
    read=Vr, vr=3
    d=Object, ldsym
    read=Vr, vr=4
    d=Object, seq=ConditionalJump, cc=!Symbol, brch=bb_draw_forward
    d=15, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    d=16, esp=Bus
    estk=Read
    ra=2, s=Bus, d=Estk, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_stage_allocate
    ; Shared storage and stride. A source above the destination is copied
    ; bottom-up; on the same rows, a source to the left is copied right to
    ; left. Slot 9 is the first source column, slot 23 the first destination
    ; word: the source is to the left exactly when slot 9 < slot 23.
    d=10, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    d=6, esp=Bus
    estk=Read
    ra=2, s=Bus, d=Estk, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=Sign, brch=bb_draw_up
    seq=ConditionalJump, cc=!Zero, brch=bb_draw_forward
    d=9, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    d=23, esp=Bus
    estk=Read
    ra=2, s=Bus, d=Estk, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=Sign, brch=bb_draw_back
bb_draw_forward:
    d=24, esp=Bus
    d=5, estk=Bus, seq=Jump, brch=bb_draw_start
bb_draw_up:
    d=24, esp=Bus
    d=6, estk=Bus, seq=Jump, brch=bb_draw_start
bb_draw_back:
    d=24, esp=Bus
    d=7, estk=Bus, seq=Jump, brch=bb_draw_start
bb_general_direct:
    ; No source, and any halftone is disjoint. Keep the clipped stride,
    ; height, word count, rule and absolute Y across rows. Use the draw
    ; continuation for both edges, including single-word rectangles.
    d=24, esp=Bus
    d=5, estk=Bus
    d=bb_fill_next, r=Bus, rb=15, ldrb
    d=15, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=1, ldrb
    d=6, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=10, ldrb
    ra=10, rb=1, alu=MultiplyUnsigned
    alu=ProductLow, rb=0, ldrb
    d=23, esp=Bus
    estk=Read
    ra=0, s=Bus, d=Estk, alu=Add, rb=0, ldrb
    ra=0, s=Branch, brch=2, alu=Add, rb=0, ldrb
    d=8, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=11, ldrb
    d=22, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=6, ldrb
    d=4, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=7, ldrb
    ra=7, s=Branch, brch=bb_rule3, alu=Sub, cin=One, rb=12, ldrb
bb_fill_row:
    d=0, r=Bus, rb=9, ldrb
    d=65535, r=Bus, rb=14, ldrb
    d=NIL, ldsym, read=Vr, vr=5
    d=Object, seq=ConditionalJump, cc=Symbol, brch=bb_fill_select
    d=Object, page=Fetch, ra=10, s=Branch, brch=15, alu=And, rb=2, ldrb
    ra=2, s=Branch, brch=2, alu=Add, ldq
    d=Q, idx=Load
    mem=Read
    d=Object, r=Bus, s=Branch, brch=65535, alu=And, rb=14, ldrb
bb_fill_select:
    read=Vr, vr=3
    d=Object, page=Fetch
bb_fill_merge:
    ra=0, rb=9, alu=Add, ldq
    d=Q, idx=Load, prepare
    mem=Read, prepared, ra=14, rb=2, ldrb
    d=Object, r=Bus, rb=3, ldrb
    d=Register, ra=7, seq=Bus
bb_fill_next:
    ra=9, s=Branch, brch=1, alu=Add, rb=9, ldrb
    ra=9, rb=6, alu=Sub, cin=One, flags
    ra=12, flags, seq=ConditionalJump, cc=Zero, brch=bb_fill_advance
    seq=ConditionalJump, cc=!Zero, brch=bb_fill_merge
    ; Interior rule 3 covers every pixel. No destination read or mask.
    ra=9, s=Branch, brch=1, alu=Add, ldq
    r=Q, s=Register, rb=6, alu=Sub, cin=One, flags
    ra=0, rb=9, alu=Add, ldq, seq=ConditionalJump, cc=Zero, brch=bb_fill_merge
    d=Q, idx=Load
    d=Register, ra=14, mem=Write, seq=Jump, brch=bb_fill_next
bb_fill_advance:
    ra=11, s=Branch, brch=1, alu=Sub, cin=One, rb=11, ldrb, flags
    ra=1, rb=0, alu=Add, ldrb, seq=ConditionalJump, cc=Zero, brch=bb_refresh
    ra=10, s=Bus, d=1, alu=Add, rb=10, ldrb, seq=Jump, brch=bb_fill_row

; The draw loop. Each source word is read once and carried in R10 as half of
; the next window. Registers: R0 destination component of the row's first
; word, R1 source row offset, R6 words per row, R7 rule address, R8 row,
; R9 word, R11 source column, R12 source row width in words, R13 alignment,
; R14 halftone word, R15 continuation after each write. bb_merged/bb_write
; are shared with the general passes and return through R15.
bb_draw_start:
    d=24, esp=Bus
    estk=Read
    d=Estk, r=Bus, s=Branch, brch=6, alu=Sub, cin=One, flags
    d=0, r=Bus, rb=8, ldrb
    seq=ConditionalJump, cc=!Zero, brch=bb_draw_row
    d=8, esp=Bus
    estk=Read
    d=Estk, r=Bus, s=Branch, brch=1, alu=Sub, cin=One, rb=8, ldrb
bb_draw_row:
    d=6, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    ra=8, rb=2, alu=Add, ldq, ldrb
    d=15, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=3, ldrb
    ra=2, rb=3, alu=MultiplyUnsigned
    alu=ProductLow, rb=0, ldrb
    d=23, esp=Bus
    estk=Read
    ra=0, s=Bus, d=Estk, alu=Add, rb=0, ldrb
    ra=0, s=Branch, brch=2, alu=Add, rb=0, ldrb
    d=10, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    ra=8, rb=2, alu=Add, ldq, ldrb
    d=16, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=12, ldrb
    ra=2, rb=12, alu=MultiplyUnsigned
    alu=ProductLow, rb=1, ldrb
    ; Halftone word for this row, all ones without a halftone.
    d=6, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    ra=2, rb=8, alu=Add, ldq
    r=Q, s=Branch, brch=15, alu=And, rb=2, ldrb
    ra=2, s=Branch, brch=2, alu=Add, rb=2, ldrb
    d=65535, r=Bus, rb=14, ldrb
    d=NIL, ldsym
    read=Vr, vr=5
    d=Object, seq=ConditionalJump, cc=Symbol, brch=bb_draw_invariants
    d=Object, page=Fetch
    d=Register, ra=2, idx=Load
    mem=Read
    d=Object, r=Bus, rb=14, ldrb
bb_draw_invariants:
    d=0, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=13, ldrb
    d=22, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=6, ldrb
    d=4, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=7, ldrb
    d=24, esp=Bus
    estk=Read
    d=Estk, r=Bus, s=Branch, brch=7, alu=Sub, cin=One, flags
    d=9, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=11, ldrb
    seq=ConditionalJump, cc=Zero, brch=bb_back_row
    ; Left to right: carry the first word's left half, then read rightward.
    d=0, r=Bus, rb=9, ldrb
    d=bb_draw_next, r=Bus, rb=15, ldrb
    d=bb_draw_word, r=Bus, rb=5, ldrb, seq=Jump, brch=bb_draw_load
bb_back_row:
    ; Right to left: carry the last word's right half, then read leftward.
    ra=6, s=Branch, brch=1, alu=Sub, cin=One, rb=9, ldrb
    ra=6, rb=11, alu=Add, ldrb
    d=bb_back_next, r=Bus, rb=15, ldrb
    d=bb_back_first, r=Bus, rb=5, ldrb, seq=Jump, brch=bb_draw_load
bb_back_first:
    ra=11, s=Bus, d=1, alu=Sub, cin=One, rb=11, ldrb, seq=Jump, brch=bb_back_word

; R10 = source word at column R11, zero outside the row. Returns via R5.
bb_draw_load:
    d=0, r=Bus, rb=10, ldrb
    ra=11, flags
    seq=ConditionalJump, cc=Sign, brch=bb_draw_loaded
    ra=11, rb=12, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=Carry, brch=bb_draw_loaded
    read=Vr, vr=4
    d=Object, page=Fetch, ra=1, rb=11, alu=Add, ldq
    r=Q, s=Branch, brch=2, alu=Add, ldq
    d=Q, idx=Load
    mem=Read
    d=Object, r=Bus, rb=10, ldrb
    ra=10, s=Bus, d=65535, alu=And, rb=10, ldrb
bb_draw_loaded:
    d=Register, ra=5, seq=Bus

bb_draw_word:
    ; The next source word, at column R11+1, completes this word's window.
    ra=11, s=Branch, brch=1, alu=Add, rb=11, ldrb
    d=0, r=Bus, rb=2, ldrb
    ra=11, flags
    seq=ConditionalJump, cc=Sign, brch=bb_draw_window
    ra=11, rb=12, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=Carry, brch=bb_draw_window
    read=Vr, vr=4
    d=Object, page=Fetch, ra=1, rb=11, alu=Add, ldq
    r=Q, s=Branch, brch=2, alu=Add, ldq
    d=Q, idx=Load
    mem=Read
    d=Object, r=Bus, rb=2, ldrb
    ra=2, s=Bus, d=65535, alu=And, rb=2, ldrb
bb_draw_window:
    ra=10, s=Branch, brch=16, alu=Rotate, ldq
    r=Q, rb=2, alu=Or, ldq
    ra=2, rb=10, ldrb, seq=Jump, brch=bb_draw_merge

bb_back_word:
    ; The source word at column R11 completes this word's window on the left.
    d=0, r=Bus, rb=2, ldrb
    ra=11, flags
    seq=ConditionalJump, cc=Sign, brch=bb_back_window
    ra=11, rb=12, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=Carry, brch=bb_back_window
    read=Vr, vr=4
    d=Object, page=Fetch, ra=1, rb=11, alu=Add, ldq
    r=Q, s=Branch, brch=2, alu=Add, ldq
    d=Q, idx=Load
    mem=Read
    d=Object, r=Bus, rb=2, ldrb
    ra=2, s=Bus, d=65535, alu=And, rb=2, ldrb
bb_back_window:
    ra=2, s=Branch, brch=16, alu=Rotate, ldq
    r=Q, rb=10, alu=Or, ldq
    ra=2, rb=10, ldrb
    ra=11, s=Branch, brch=1, alu=Sub, cin=One, rb=11, ldrb

; Q is the 32-bit window. Rotate by the alignment, take the high half, apply
; the halftone, read the destination word, and enter the rule.
bb_draw_merge:
    r=Q, rb=13, alu=Rotate, ldq
    r=Q, s=Branch, brch=16, alu=Rotate, rb=2, ldrb
    ra=2, s=Bus, d=65535, alu=And, rb=2, ldrb
    ra=14, rb=2, alu=And, ldrb
    ra=0, rb=9, alu=Add, ldq, read=Vr, vr=3
    d=Object, page=Fetch
    d=Q, idx=Load, prepare
    mem=Read, prepared
    d=Object, r=Bus, rb=3, ldrb
    d=Register, ra=7, seq=Bus

bb_draw_continue:
    d=Register, ra=15, seq=Bus
bb_draw_next:
    ra=9, s=Branch, brch=1, alu=Add, rb=9, ldrb
    ra=9, rb=6, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_draw_word
    seq=Jump, brch=bb_draw_row_next
bb_back_next:
    ra=9, flags
    seq=ConditionalJump, cc=Zero, brch=bb_draw_row_next
    ra=9, s=Bus, d=1, alu=Sub, cin=One, rb=9, ldrb, seq=Jump, brch=bb_back_word
bb_draw_row_next:
    d=24, esp=Bus
    estk=Read
    d=Estk, r=Bus, s=Branch, brch=6, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=Zero, brch=bb_draw_row_up
    ra=8, s=Branch, brch=1, alu=Add, rb=8, ldrb
    d=8, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    ra=8, rb=2, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_draw_row
    seq=Jump, brch=bb_refresh
bb_draw_row_up:
    ra=8, flags
    seq=ConditionalJump, cc=Zero, brch=bb_refresh
    ra=8, s=Bus, d=1, alu=Sub, cin=One, rb=8, ldrb, seq=Jump, brch=bb_draw_row
bb_stage_allocate:
    d=24, esp=Bus
    d=2, estk=Bus
    d=31, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    ; Allocate a word-format scratch object sized to the clipped word grid.
    ; Its class follows the destination bitmap; its body contains no pointers.
    ; The allocation can collect: Forms and source bitmaps remain rooted.
    read=Vr, vr=3
    d=Object, page=Fetch
    read=Type
    ra=2, s=Branch, brch=1, alu=Add, rb=2, ldrb
    d=Object, ra=2, page=Allocate, size=ra, scan=0
    d=21, esp=Bus
    d=Object, estk=Bus
    d=1, idx=Load
    d=1, mem=Write
    seq=Jump, brch=bb_pass_start
bb_staged:
    d=1, esp=Bus
    estk=Read
    d=Estk, ldvr, vr=3
    d=2, idx=Load, read=Vr, vr=3
    d=Object, page=Fetch
    mem=Read
    d=Object, ldvr, vr=3
    d=21, esp=Bus
    estk=Read
    d=Estk, ldvr, vr=4
    d=4, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=13, ldrb
    d=0, r=Bus, rb=8, ldrb
    d=2, r=Bus, rb=10, ldrb
; R8/R9 row/column, R10 scratch component, R11 destination component.
; R13 selects a three-instruction Boolean rule using the original 0..15 order.
bb_merge_row:
    d=6, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    ra=8, rb=2, alu=Add, ldq, ldrb
    d=15, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=3, ldrb
    ra=2, rb=3, alu=MultiplyUnsigned
    alu=ProductLow, rb=11, ldrb
    d=23, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    ra=11, rb=2, alu=Add, ldq
    r=Q, s=Branch, brch=2, alu=Add, rb=11, ldrb
    d=0, r=Bus, rb=9, ldrb
bb_merge_word:
    read=Vr, vr=4
    d=Object, page=Fetch
    d=Register, ra=10, idx=Load
    mem=Read
    d=Object, r=Bus, rb=2, ldrb
    read=Vr, vr=3
    d=Object, page=Fetch
    d=Register, ra=11, idx=Load, prepare
    mem=Read, prepared
    d=Object, r=Bus, rb=3, ldrb
    d=Register, ra=13, seq=Bus
; Three words per rule, including explicit no-ops. Never remove padding:
; both direct and snapshot paths compute this table address rather than lookup.
bb_rule0:
    d=0, r=Bus, ldq
    seq=Continue
    seq=Jump, brch=bb_merged
bb_rule1:
    ra=2, rb=3, alu=And, ldq
    seq=Continue
    seq=Jump, brch=bb_merged
bb_rule2:
    ra=3, alu=Not, rb=4, ldrb
    ra=2, rb=4, alu=And, ldq
    seq=Jump, brch=bb_merged
bb_rule3:
    ra=2, ldq
    seq=Continue
    seq=Jump, brch=bb_merged
bb_rule4:
    ra=2, alu=Not, rb=4, ldrb
    ra=3, rb=4, alu=And, ldq
    seq=Jump, brch=bb_merged
bb_rule5:
    ra=3, ldq
    seq=Continue
    seq=Jump, brch=bb_merged
bb_rule6:
    ra=2, rb=3, alu=Xor, ldq
    seq=Continue
    seq=Jump, brch=bb_merged
bb_rule7:
    ra=2, rb=3, alu=Or, ldq
    seq=Continue
    seq=Jump, brch=bb_merged
bb_rule8:
    ra=2, rb=3, alu=Or, ldq
    r=Q, alu=Not, ldq
    seq=Jump, brch=bb_merged
bb_rule9:
    ra=2, rb=3, alu=Xor, ldq
    r=Q, alu=Not, ldq
    seq=Jump, brch=bb_merged
bb_rule10:
    ra=3, alu=Not, ldq
    seq=Continue
    seq=Jump, brch=bb_merged
bb_rule11:
    ra=3, alu=Not, rb=4, ldrb
    ra=2, rb=4, alu=Or, ldq
    seq=Jump, brch=bb_merged
bb_rule12:
    ra=2, alu=Not, ldq
    seq=Continue
    seq=Jump, brch=bb_merged
bb_rule13:
    ra=2, alu=Not, rb=4, ldrb
    ra=3, rb=4, alu=Or, ldq
    seq=Jump, brch=bb_merged
bb_rule14:
    ra=2, rb=3, alu=And, ldq
    r=Q, alu=Not, ldq
    seq=Jump, brch=bb_merged
bb_rule15:
    d=65535, r=Bus, ldq
    seq=Continue
    seq=Jump, brch=bb_merged
bb_merged:
    r=Q, rb=4, ldrb
    ra=9, flags
    seq=ConditionalJump, cc=Zero, brch=bb_first_mask
    d=22, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=6, ldrb
    ra=9, s=Branch, brch=1, alu=Add, rb=2, ldrb
    ra=2, rb=6, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=Zero, brch=bb_last_mask
    ; Interior words replace all sixteen pixels. Q still holds the Boolean
    ; result: the boundary tests above never write it. Clear its upper half
    ; (complement rules can set those bits), without the edge-preserving merge.
    r=Q, s=Bus, d=65535, alu=And, ldq, seq=Jump, brch=bb_write
bb_last_mask:
    d=26, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=5, ldrb, seq=Jump, brch=bb_masked
bb_first_mask:
    d=25, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=5, ldrb
    d=22, esp=Bus
    estk=Read
    d=Estk, r=Bus, s=Branch, brch=1, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_masked
    ; A one-word rectangle must honor both edge masks. R6 stays the word
    ; count, which the draw loop keeps there.
    d=26, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    ra=2, rb=5, alu=And, ldq, ldrb
bb_masked:
    ; D XOR ((new XOR D) AND writeMask) preserves untouched edge pixels.
    ra=4, rb=3, alu=Xor, ldq
    r=Q, s=Register, rb=5, alu=And, ldq
    r=Q, s=Register, rb=3, alu=Xor, ldq
    ; The prepared destination survives Boolean/mask arithmetic. Complete its
    ; write while the stack/NUMERIK units advance the rectangle traversal.
    ; The next object access (or primitive exit) drains the pending write.
bb_write:
    d=Q, mem=Write, prepared, launch
    d=24, esp=Bus
    estk=Read
    d=Estk, r=Bus, s=Branch, brch=5, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Sign, brch=bb_draw_continue
    ra=10, s=Branch, brch=1, alu=Add, rb=10, ldrb
    ra=11, s=Branch, brch=1, alu=Add, rb=11, ldrb
    ra=9, s=Branch, brch=1, alu=Add, rb=9, ldrb
    d=22, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    ra=9, rb=2, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_merge_word
    ra=8, s=Branch, brch=1, alu=Add, rb=8, ldrb
    d=8, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    ra=8, rb=2, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_merge_row
    seq=Jump, brch=bb_refresh
; Shared Form validator: input VR3, return address R7, failure address R15.
; Returns Object/VR3=bits, R2/R3=width/height, R4=16-bit stride. R5..7 and
; slot 0 are scratch; slot 30 retains the return address during word scanning.
; Validate layout and storage bounds here. The rectangle pass checks pixel
; words later, after clipping. Unrelated bitmap contents are not inspected.
bb_form:
    d=30, esp=Bus
    ra=7, estk=Alu
    read=Vr, vr=3
    d=Object, ldsym
    d=SymbolHigh, r=Bus, s=Branch, brch=192, alu=And, rb=6, ldrb
    ra=6, s=Branch, brch=128, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_invalid
    d=Symbol, page=Fetch
    read=Size
    d=Object, r=Bus, s=Branch, brch=5, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Carry, brch=bb_invalid
    read=Representation
    d=Object, r=Bus, s=Branch, brch=7, alu=And, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_invalid
    d=3, idx=Load
    mem=Read
    d=0, esp=Bus
    d=Object, ldsym, r=Bus, rb=2, ldrb, estk=Compact, compact=2
    d=Estk, seq=ConditionalJump, cc=!Symbol, brch=bb_invalid
    ra=2, s=Branch, brch=16383, alu=SubReverse, cin=One, flags
    seq=ConditionalJump, cc=!Carry, brch=bb_invalid
    idx=Increment
    mem=Read
    d=Object, ldsym, r=Bus, rb=3, ldrb, estk=Compact, compact=2
    d=Estk, seq=ConditionalJump, cc=!Symbol, brch=bb_invalid
    ra=3, s=Branch, brch=16383, alu=SubReverse, cin=One, flags
    seq=ConditionalJump, cc=!Carry, brch=bb_invalid
    d=2, idx=Load
    mem=Read
    d=Object, ldvr, vr=3, ldsym
    d=SymbolHigh, r=Bus, s=Branch, brch=192, alu=And, rb=6, ldrb
    ra=6, s=Branch, brch=128, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_invalid
    d=Symbol, page=Fetch
    read=Representation
    d=Object, r=Bus, s=Branch, brch=7, alu=And, rb=4, ldrb
    ra=4, s=Branch, brch=1, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_invalid
    ra=2, s=Branch, brch=15, alu=Add, rb=4, ldrb
    ra=4, s=Branch, brch=28, alu=Rotate, rb=4, ldrb
    ra=4, s=Branch, brch=2047, alu=And, rb=4, ldrb
    ra=4, rb=3, alu=MultiplyUnsigned
    alu=ProductLow, rb=6, ldrb
    ra=6, s=Branch, brch=1, alu=Add, rb=6, ldrb
    read=Size
    d=Object, r=Bus, s=Register, rb=6, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Carry, brch=bb_invalid
    seq=Jump, brch=bb_form_done
; Full validation is reserved for a refresh whose registered geometry differs
; from the destination Form. Ordinary copies do not scan pixel words.
bb_full_pixels:
    d=30, esp=Bus
    ra=7, estk=Alu
    d=1, r=Bus, rb=5, ldrb
bb_validate:
    ra=5, rb=6, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=Zero, brch=bb_form_done
    ra=5, s=Branch, brch=1, alu=Add, rb=5, ldrb
    d=Register, ra=5, idx=Load
    mem=Read
    d=Object, ldsym, r=Bus, rb=7, ldrb
    d=Register, ra=7, seq=ConditionalJump, cc=!Symbol, brch=bb_invalid
    ra=7, s=Bus, d=0xffff0000, alu=And, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_invalid
    seq=Jump, brch=bb_validate
bb_form_done:
    d=30, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=7, ldrb
    read=Vr, vr=3
    d=Register, ra=7, seq=Bus
; Clip one axis (R0=0 for x, 1 for y), with R7 as return address.
; Intersect parameter t with [0, extent), destination bounds, clip bounds,
; and source bounds when present. R12/R13 accumulate lower/upper limits.
; Adjust destination and source by the same lower limit; store the new extent.
; Inputs are bounded to 15 signed bits, so intermediate arithmetic fits i32.
bb_clip:
    ra=0, s=Branch, brch=5, alu=Add, ldq
    d=Q, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=2, ldrb
    ra=0, s=Branch, brch=9, alu=Add, ldq
    d=Q, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=3, ldrb
    ra=0, s=Branch, brch=7, alu=Add, ldq
    d=Q, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=4, ldrb
    ra=0, s=Branch, brch=11, alu=Add, ldq
    d=Q, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=5, ldrb
    ra=0, s=Branch, brch=13, alu=Add, ldq
    d=Q, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=6, ldrb
    ra=0, s=Branch, brch=17, alu=Add, ldq
    d=Q, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=10, ldrb
    ra=0, s=Branch, brch=19, alu=Add, ldq
    d=Q, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=11, ldrb
    ra=4, flags
    seq=ConditionalJump, cc=Zero, brch=bb_success
    seq=ConditionalJump, cc=Sign, brch=bb_success
    ra=6, flags
    seq=ConditionalJump, cc=Zero, brch=bb_success
    seq=ConditionalJump, cc=Sign, brch=bb_success
    ra=5, rb=6, alu=Add, ldq, ldrb
    d=0, r=Bus, rb=12, ldrb
    ra=4, rb=13, ldrb
    ra=2, s=Branch, brch=0, alu=SubReverse, cin=One, rb=14, ldrb
    ra=14, rb=12, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=Sign, brch=bb_dest_low_done
    ra=14, rb=12, ldrb
bb_dest_low_done:
    ra=5, rb=2, alu=Sub, cin=One, ldq
    r=Q, rb=14, ldrb
    ra=14, rb=12, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=Sign, brch=bb_clip_low_done
    ra=14, rb=12, ldrb
bb_clip_low_done:
    ra=10, rb=2, alu=Sub, cin=One, ldq
    r=Q, rb=14, ldrb
    ra=14, rb=13, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Sign, brch=bb_dest_high_done
    ra=14, rb=13, ldrb
bb_dest_high_done:
    ra=6, rb=2, alu=Sub, cin=One, ldq
    r=Q, rb=14, ldrb
    ra=14, rb=13, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Sign, brch=bb_clip_high_done
    ra=14, rb=13, ldrb
bb_clip_high_done:
    d=NIL, ldsym
    read=Vr, vr=4
    d=Object, seq=ConditionalJump, cc=Symbol, brch=bb_clip_finish
    ra=3, s=Branch, brch=0, alu=SubReverse, cin=One, rb=14, ldrb
    ra=14, rb=12, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=Sign, brch=bb_src_low_done
    ra=14, rb=12, ldrb
bb_src_low_done:
    ra=11, rb=3, alu=Sub, cin=One, ldq
    r=Q, rb=14, ldrb
    ra=14, rb=13, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Sign, brch=bb_src_high_done
    ra=14, rb=13, ldrb
bb_src_high_done:
bb_clip_finish:
    ra=13, rb=12, alu=Sub, cin=One, ldq, flags
    seq=ConditionalJump, cc=Zero, brch=bb_success
    seq=ConditionalJump, cc=Sign, brch=bb_success
    r=Q, rb=4, ldrb
    ra=12, rb=2, alu=Add, ldq, ldrb
    ra=12, rb=3, alu=Add, ldq, ldrb
    ra=0, s=Branch, brch=5, alu=Add, ldq
    d=Q, esp=Bus
    ra=2, estk=Alu
    ra=0, s=Branch, brch=9, alu=Add, ldq
    d=Q, esp=Bus
    ra=3, estk=Alu
    ra=0, s=Branch, brch=7, alu=Add, ldq
    d=Q, esp=Bus
    ra=4, estk=Alu
    d=Register, ra=7, seq=Bus
; Read source word R11 from the selected bitmap, using row base R6 and
; stride R3. Return raw word R2 (zero outside the row) through R7.
bb_source_word:
    d=0, r=Bus, rb=2, ldrb
    ra=11, flags
    seq=ConditionalJump, cc=Sign, brch=bb_source_zero
    ra=11, rb=3, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=Carry, brch=bb_source_zero
    ra=6, rb=11, alu=Add, ldq
    r=Q, s=Branch, brch=2, alu=Add, ldq
    d=Q, idx=Load
    mem=Read
    ; Two source words share a rotated window: keep only this word's pixels.
    d=Object, r=Bus, rb=2, ldrb
    ra=2, s=Bus, d=65535, alu=And, rb=2, ldrb
bb_source_zero:
    d=Register, ra=7, seq=Bus
; Explicit presentation: inspect rooted cursor/display Forms after the draw.
; Match their bitmap identities, including alias Forms. Upload changed
; 32-bit groups when geometry matches, otherwise a complete frame. The
; external endpoint accepts pixel words and knows nothing about guest Forms.
; R1 scans private-state components 38/39 and survives validation/upload.
; Drawing is complete. Repurpose scratch slot21 for the destination bitmap
; identity, then inspect cursor/display registrations independently.
bb_refresh:
    read=Vr, vr=3
    d=21, esp=Bus
    d=Object, estk=Bus
    d=38, r=Bus, rb=1, ldrb
bb_refresh_scan:
    d=29, r=Bus, rb=7, ldrb
    ra=7, d=Root, ldsym
    d=NIL, seq=ConditionalJump, cc=Symbol, brch=bb_success
    d=Symbol, page=Fetch
    d=Register, ra=1, idx=Load
    mem=Read
    d=Object, ldvr, vr=3, ldsym
    d=NIL, seq=ConditionalJump, cc=Symbol, brch=bb_refresh_next
    ; Drawing has committed. A malformed registered Form now stops the runtime,
    ; rather than falling back and applying an already completed BitBlt twice.
    d=bad_state, r=Bus, rb=15, ldrb
    d=bb_refresh_form, r=Bus, rb=7, ldrb, seq=Jump, brch=bb_form
bb_refresh_form:
    d=Object, ldvr, vr=4
    d=21, esp=Bus
    estk=Read
    d=Estk, ldsym
    read=Vr, vr=4
    d=Object, seq=ConditionalJump, cc=!Symbol, brch=bb_refresh_next
    ra=4, rb=10, ldrb
    ra=2, s=Branch, brch=31, alu=Add, rb=11, ldrb
    ra=11, s=Branch, brch=27, alu=Rotate, rb=11, ldrb
    ra=11, s=Branch, brch=1023, alu=And, rb=11, ldrb
    d=0x410, r=Bus, rb=0, ldrb
    ra=1, s=Branch, brch=38, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=Zero, brch=bb_refresh_geometry
    d=0x510, r=Bus, rb=0, ldrb
bb_refresh_geometry:
    ; Rectangles have the destination Form's geometry. A differently shaped
    ; alias, or a changed device geometry, requires a full replacement instead.
    d=17, esp=Bus
    estk=Read
    ra=2, s=Bus, d=Estk, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_refresh_full
    d=18, esp=Bus
    estk=Read
    ra=3, s=Bus, d=Estk, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_refresh_full
    ra=0, s=Branch, brch=8, alu=Add, rb=7, ldrb
    ra=7, io=Read
    ra=2, s=Bus, d=Device, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_refresh_full
    ra=7, s=Branch, brch=4, alu=Add, rb=7, ldrb
    ra=7, io=Read
    ra=3, s=Bus, d=Device, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_refresh_full
    ra=7, s=Branch, brch=4, alu=Add, rb=7, ldrb
    ra=7, io=Read
    ra=11, s=Bus, d=Device, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_refresh_full
    d=bb_refresh_next, r=Bus, rb=15, ldrb, seq=Jump, brch=bitmap_patch
bb_refresh_full:
    d=bb_refresh_upload, r=Bus, rb=7, ldrb, seq=Jump, brch=bb_full_pixels
bb_refresh_upload:
    d=bb_refresh_next, r=Bus, rb=15, ldrb, seq=Jump, brch=bitmap_upload
bb_refresh_next:
    ra=1, s=Branch, brch=1, alu=Add, rb=1, ldrb
    ra=1, s=Branch, brch=40, alu=Sub, cin=One, flags
    seq=ConditionalJump, cc=!Zero, brch=bb_refresh_scan
    seq=Jump, brch=bb_success
bb_invalid:
    d=Register, ra=15, seq=Bus
bb_success:
    ; Release the prepared bitmap root after the final pending write completes.
    idx=Clear, prepare
    read=Vr, vr=6
    d=Object, ldvr, vr=5
    d=27, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=8, ldrb
    d=28, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=9, ldrb
    d=0, esp=Bus, sp=Bus
    d=0, r=Bus, rb=1, ldrb, estk=Bus
    seq=Jump, brch=send_result
bb_failed:
    d=27, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=8, ldrb
    d=28, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=9, ldrb
    d=29, esp=Bus
    estk=Read
    d=Estk, r=Bus, rb=15, ldrb
    d=0, esp=Bus, sp=Bus
    d=0, r=Bus, rb=1, ldrb, estk=Bus
    seq=Jump, brch=primitive_failed

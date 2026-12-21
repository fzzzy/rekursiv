; Only the taken dispatch exchanges operand buffers.
.entry start
.nam 0, 1, 41
.nam 1, 2, 97
.map 2, second
start:
    fetch=Nam, apc=Increment
    fetch=Nam, ahead
    fetch=Map
    seq=ConditionalDispatch, cc=!Always
    d=0xa000000064, page=Allocate, size=1, scan=0
    idx=One
    d=Namarg, mem=Write, seq=Jump, brch=resume
    halt
resume:
    d=Namarg, r=Bus, rb=0, ldrb, seq=ConditionalDispatch, cc=Always
    halt
second:
    d=Namarg, r=Bus, rb=1, ldrb
    mem=Read
    d=Object, r=Bus, rb=2, ldrb
    halt

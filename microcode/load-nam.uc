; Load two abstract instructions at 254 and 255 from the D bus.
.entry start
.map 1, first
.map 2, second
start:
    d=254, apc=Bus
    d=0x40000003, wrnam, apc=Increment
    d=0x80000007, wrnam, apc=Increment
    d=254, apc=Bus
    fetch=Nam, apc=Increment
    fetch=Map
    seq=Dispatch
first:
    d=Namarg, r=Bus, rb=0, ldrb
    fetch=Nam
    fetch=Map
    seq=Dispatch
second:
    d=Namarg, ra=0, alu=Add, s=Bus, rb=1, ldrb
    halt

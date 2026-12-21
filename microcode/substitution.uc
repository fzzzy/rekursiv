; Alternate sources and destinations while the static selectors stay at R7.
; Low 16 bits are a signed literal. Bits 20..23 and 24..27 select A and B.
.nam 0, 0, 0x0f000003
.nam 1, 0, 0x00f0fffe
.entry start
start:
    d=10, r=Bus, rb=0, ldrb
    fetch=Nam, apc=Increment
    ra=7, rb=11, subra, subbrch, alu=Add, s=Branch, ldrb
    ra=11, rb=7, subrb, ldrb
    fetch=Nam
    ra=7, rb=11, subra, subbrch, alu=Add, s=Branch, ldrb
    ra=11, rb=7, subrb, ldrb
    ra=7, rb=1, subra, ldrb
    ra=7, rb=3, subra=Dst, ldrb
    ra=7, rb=7, subra, subrb, ldrb
    ra=7, rb=4, subra=Dst, ldrb
    ra=1, rb=7, subrb=Src, ldrb
    d=40, r=Bus, rb=7, subrb, ldrb
    ra=1, rb=2, subbrch, s=Branch, alu=Add, ldrb, seq=Jump, brch=done
    d=123, r=Bus, rb=7, ldrb
done:
    halt

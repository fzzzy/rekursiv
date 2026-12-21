; A valid store commits R3. A rejected store takes the branch and leaves R3 alone.
.entry start
start:
    d=0xa000000064, page=Allocate, size=1, scan=0
    idx=One
    d=42, mem=Write, r=Bus, rb=3, ldrb, cc=!ObjectOk, seq=ConditionalJump, brch=failed
    idx=Two
    d=99, mem=Write, r=Bus, rb=3, ldrb, cc=!ObjectOk, seq=ConditionalJump, brch=repair
failed:
    halt
repair:
    idx=One
    mem=Read, cc=!ObjectOk, seq=ConditionalJump, brch=failed
    d=Object, r=Bus, rb=4, ldrb
    halt

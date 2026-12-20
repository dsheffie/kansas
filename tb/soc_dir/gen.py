#!/usr/bin/env python3
# gen.py SEED NOPS OUT.S: a reset-vector program of random 53C94 / Grand Central accesses
import random, sys
seed, n, out = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
R = random.Random(seed)
o = []
def li(r, v):
    o.append(f" lis {r},{(v >> 16) & 0xffff:#x}\n ori {r},{r},{v & 0xffff:#x}")
def gap():
    for _ in range(R.choice([0, 0, 0, 1, 3, 20, 60])):
        o.append(" addi 20,20,1")
def fold(r):
    o.append(f" rotlwi 3,3,5\n xor 3,3,{r}\n addi 3,3,1")
def st(off, v):
    li(5, v); li(6, off); o.append(" stwbrx 5,10,6")
def ld(off):
    li(6, off); o.append(" lwbrx 4,10,6"); fold(4)
M = 1 << 0xc
o.append(" .text\n .globl _start\n_start:")
li(7, 0xf2800000); li(8, 0xf2c00000)
li(5, 0x10010); o.append(" stwbrx 5,0,7\n eieio")
li(5, 0xf3000000); o.append(" stwbrx 5,0,8\n eieio")
li(5, 0x10004); o.append(" stwbrx 5,0,7\n eieio")
li(5, 0x6); o.append(" stwbrx 5,0,8\n eieio")
li(10, 0xf3000000); li(11, 0xf3010000); li(12, 0xf3013000); li(3, seed)
up = False
lab = 0
DESC, DATA = 0x10000, 0x20000
def program():
    """channel 0: STORE_QUADs to RAM; chip and channel accesses behind it while it runs"""
    global lab
    d = DESC + 16 * R.randrange(64)
    nq = R.randrange(1, 5); dst = []
    def stle(a, v): li(5, v); li(6, a); o.append(" stwbrx 5,0,6")
    for q in range(nq + 1):
        a = DATA + 4 * R.randrange(64)
        stle(d + 16 * q, 0x70000000 if q == nq else 0x40000004 | R.choice([0, 0, 3 << 20]))
        stle(d + 16 * q + 4, a); stle(d + 16 * q + 8, R.getrandbits(32)); stle(d + 16 * q + 12, 0)
        dst.append(a)
    o.append(" sync")
    st(0x8000, 0xffff0000); st(0x800c, d); st(0x8000, 0x80008000)
    for _ in range(R.randrange(4)):
        k = R.randrange(4)
        if k == 0: v = R.randrange(256); o.append(f" li 5,{v}\n stb 5,0xc0(11)\n lbz 4,0xc0(11)"); fold(4)
        elif k == 1: ld(0x8010 + 4 * R.randrange(3))
        elif k == 2: o.append(" lbz 4,0xb0(11)"); fold(4)
        else: st(0x8010 + 4 * R.randrange(3), 0)
    lab += 1
    li(6, 0x8004); o.append(f"5{lab}: lwbrx 4,10,6\n andi. 4,4,0x400\n bne 5{lab}b")
    for a in dst[:nq]:
        li(6, a); o.append(" lwbrx 4,0,6"); fold(4)
    li(6, d + 12); o.append(" lwbrx 4,0,6"); fold(4)
    ld(0x800c)
for i in range(n):
    gap()
    k = R.randrange(100)
    if k < 14 and not up:
        o.append(" li 5,0x03\n stb 5,0x30(11)"); up = True          # reset the bus: the level rises,
        lab += 1                                                    # in the chip's own time
        o.append(f"5{lab}: lbz 4,0x40(11)\n andi. 4,4,0x80\n beq 5{lab}b")
    elif k < 28 and up:
        o.append(" lbz 4,0x50(11)"); fold(4); up = False            # the interrupt status: it drops
        if R.randrange(2): st(0x28, R.choice([M, 0x80000000, M | 0x7ff]))   # ... and clear at once
    elif k < 45:
        for _ in range(R.randrange(1, 4)):
            o.append(f" li 5,{R.randrange(4)}\n stb 5,0x40(11)")     # posted stores to the chip
    elif k < 55: st(0x24, R.choice([0, M, 0x80000000, 0x80000000 | M, R.getrandbits(32)]))
    elif k < 68: st(0x28, R.choice([M, 0x80000000, R.getrandbits(32), 0x7ff]))
    elif k < 72: st(0x2c, R.getrandbits(32))
    elif k < 76:
        a = R.randrange(0x20, 0x30); sz = R.choice(["lbz", "lhz"])
        if sz == "lhz": a &= ~1
        if (a & 3) == 0:
            o.append(f" {sz} 4,{a}(10)"); fold(4)
    elif k < 80: program()
    elif k < 84:
        a, v = R.choice([0xb0, 0xc0, 0xd0]), R.randrange(64)          # the chip's and the channel's registers
        o.append(f" li 5,{v}\n stb 5,{a:#x}(11)"); st(0x8010 + 4 * R.randrange(3), 0)
        o.append(f" lbz 4,{a:#x}(11)"); fold(4)
        ld(0x8010 + 4 * R.randrange(3))
    else: ld(R.choice([0x20, 0x20, 0x24, 0x28, 0x2c, 0x2c]))
    if i % 64 == 63: o.append(" bl puthex")
o.append(" bl puthex\n li 5,0x2e\n stb 5,0x30(12)\n9: b 9b")
o.append("""puthex:
 li 9,8
 mtctr 9
 mr 15,3
1: rotlwi 15,15,4
 andi. 16,15,15
 cmpwi 16,10
 addi 16,16,0x30
 blt 2f
 addi 16,16,0x27
2: stb 16,0x30(12)
 bdnz 1b
 li 16,10
 stb 16,0x30(12)
 blr""")
open(out, "w").write("\n".join(o) + "\n")

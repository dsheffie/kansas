#!/usr/bin/env python3
"""mkimg.py <program.elf> <outdir>

DDR image of a Kansas minimal-board boot (Linux's: kansas_arm -f) for the F2
XSIM test, laid out the way kansas_arm lays it out with DDR base 0:
  - each ELF PT_LOAD segment at its physical address (guest RAM: DDR = PA,
    below 256 MB), BSS zeroed
  - the reset stub (somerset sysboard.hh sysboard_reset_stub: real mode,
    vectors at 0, MSR[ME], then the entry) at the reset vector, PA 0xfff00100,
    which kansas_soc serves from ROM_DDR 0x10000000 + PA[21:0]
Guest memory is big-endian: byte i of DDR is guest byte i.

Writes one hex file per region (32-bit words, little-endian, one per line: byte i
of a 64-byte PCIS beat is bits 8i+7:8i) and manifest.txt with a line per region,
"<ddr_addr> <nwords> <hexfile>" (hex, hex, absolute path).  Regions are padded
with zeros to whole 64-byte beats.  Derived from henry's f2/verif/mkimg.py."""
import os
import struct
import sys

RAM_SIZE = 0x10000000
ROM_DDR = 0x10000000
RESET_PC = 0xfff00100


def reset_stub(entry):
    w = [0x3ca00000 | (entry >> 16),      # lis r5, entry@h
         0x60a50000 | (entry & 0xffff),   # ori r5, r5, entry@l
         0x7cba03a6,                      # mtsrr0 r5
         0x38801000,                      # li r4, MSR_ME
         0x7c9b03a6,                      # mtsrr1 r4
         0x38800000,                      # li r4, 0
         0x38a00000,                      # li r5, 0
         0x4c000064]                      # rfi
    return b''.join(struct.pack('>I', x) for x in w)


def elf_segments(path):
    d = open(path, 'rb').read()
    if d[:4] != b'\x7fELF' or d[4] != 1 or d[5] != 2:
        sys.exit(f'mkimg: {path} is not a 32-bit big-endian ELF')
    entry, phoff = struct.unpack('>II', d[24:32])
    phentsize, phnum = struct.unpack('>HH', d[42:46])
    segs = []
    for i in range(phnum):
        p = phoff + i * phentsize
        ptype, off, vaddr, paddr, filesz, memsz = struct.unpack('>IIIIII', d[p:p + 24])
        if ptype == 1 and memsz != 0:
            if paddr + memsz > RAM_SIZE:
                sys.exit(f'mkimg: segment at PA {paddr:#x} is outside guest RAM')
            segs.append((paddr, d[off:off + filesz] + bytes(memsz - filesz)))
    return entry, segs


def main():
    prog, out = sys.argv[1], os.path.abspath(sys.argv[2])
    os.makedirs(out, exist_ok=True)
    entry, regions = elf_segments(prog)
    regions.append((ROM_DDR + (RESET_PC & 0x3fffff), reset_stub(entry)))
    with open(os.path.join(out, 'manifest.txt'), 'w') as man:
        for n, (ddr, data) in enumerate(regions):
            pad = ddr % 64
            ddr -= pad
            data = bytes(pad) + data
            data = data + bytes(-len(data) % 64)
            hexf = os.path.join(out, f'region{n}.hex')
            with open(hexf, 'w') as h:
                for (w,) in struct.iter_unpack('<I', data):
                    h.write(f'{w:08x}\n')
            man.write(f'{ddr:x} {len(data) // 4:x} {hexf}\n')
            print(f'mkimg: DDR {ddr:#010x}, {len(data)} bytes')
    print(f'mkimg: entry {entry:#010x}')


if __name__ == '__main__':
    main()

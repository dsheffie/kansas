# mkrom.py BIN ROM: place BIN (linked at 0xfff00000) at offset 0x300000 of a 4 MB image
import sys
b = open(sys.argv[1], 'rb').read()
assert len(b) <= 0x100000, 'image larger than 1 MB'
rom = bytearray(0x300000) + b + bytearray(0x100000 - len(b))
assert len(rom) == 4 << 20
open(sys.argv[2], 'wb').write(rom)

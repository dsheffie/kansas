# mktrace.py IN.vtr OUT.bin: a recorded SST-1 bus trace (sst1ref/TRACE_FORMAT.md)
# as big-endian words, the pixels of its frames left out
import array, struct, sys
b = open(sys.argv[1], 'rb').read()
out, o = [], 0
while o < len(b):
    e = o
    while e < len(b) and b[e:e + 4] != b'\2\0\0\0':
        e += 16
    out.append(b[o:e])
    if e < len(b):
        w, h = struct.unpack_from('<2I', b, e + 4)
        out.append(b[e:e + 16])
        e += 16 + 2 * w * h
    o = e
a = array.array('I', b''.join(out))
if sys.byteorder == 'little':
    a.byteswap()
open(sys.argv[2], 'wb').write(a.tobytes())

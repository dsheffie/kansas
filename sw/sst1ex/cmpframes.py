# cmpframes.py TRACE.vtr DIR: the golden frames of the trace against ppc_iss's
# --sst1-dump of the same run (the swaps before the first golden frame included)
import array, glob, struct, sys
b = open(sys.argv[1], 'rb').read()
gold, o = [], 0
while o < len(b):
    k, w, h, _ = struct.unpack_from('<4I', b, o)
    o += 16
    if k == 2:
        gold.append((w, h, b[o:o + 2 * w * h]))
        o += 2 * w * h
names = sorted(glob.glob(sys.argv[2] + '/sst1_*.ppm'))
same = 0
for (w, h, g), n in zip(gold, names):
    a = array.array('H', g)
    if sys.byteorder == 'big':
        a.byteswap()
    rgb = bytearray(3 * w * h)
    rgb[0::3] = bytes((p >> 11) << 3 | p >> 13 for p in a)
    rgb[1::3] = bytes((p >> 5 & 63) << 2 | (p >> 9 & 3) for p in a)
    rgb[2::3] = bytes((p & 31) << 3 | (p >> 2 & 7) for p in a)
    ok = open(n, 'rb').read() == b'P6\n%d %d\n255\n' % (w, h) + rgb
    same += ok
    if not ok:
        print('DIFFERS', n)
print('%d golden frames, %d displayed, %d identical' % (len(gold), len(names), same))
sys.exit(not (len(gold) == len(names) == same))

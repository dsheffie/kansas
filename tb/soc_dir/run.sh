#!/bin/bash
# run.sh: the directed whole-SoC test.  gen.py writes a ROM of random 53C94,
# DMA channel and Grand Central accesses that prints a hash of everything it read on the ESCC;
# kansas_core's 32 hashes must be ppc_iss's.
#
#   ./run.sh                     SEEDS="1 .. 12", each under the four options below
#   ./run.sh SEED [options]      one run (--win-lat N, --nack-every N, ...)
#
# CORE (../kansas_core) and ISS (../../powermac-sim/ppc_iss, the --mac one) name other binaries;
# NOPS is the number of random operations.  Everything goes to build/.
cd "$(dirname "$0")" || exit 1
CORE=$(readlink -f "${CORE:-../kansas_core}")
ISS=$(readlink -f "${ISS:-../../powermac-sim/ppc_iss}")
NOPS=${NOPS:-2000}
CLANG=${CLANG:-clang}
LLD=${LLD:-ld.lld}
OBJCOPY=${OBJCOPY:-llvm-objcopy}
command -v "$OBJCOPY" > /dev/null || OBJCOPY="objcopy -I elf32-big"
for b in "$CORE" "$ISS"; do
  [ -x "$b" ] || { echo "run.sh: no $b (make kansas_core here, ppc_iss in somerset)"; exit 1; }
done
mkdir -p build
hashes() { grep -aE '^[0-9a-f]{8}$' "$1"; }

# the ROM: the code at the reset vector, 0xfff00100, in a 4MB image; and the ISS's answer
rom() {
  local t=build/t$1
  python3 gen.py "$1" "$NOPS" $t.S &&
  $CLANG -target powerpc-unknown-linux-gnu -c $t.S -o $t.o &&
  $LLD -static -e _start -Ttext=0xfff00100 $t.o -o $t.elf &&
  $OBJCOPY -O binary -j .text $t.elf $t.bin &&
  truncate -s 0 $t.rom && truncate -s 4M $t.rom &&
  dd if=$t.bin of=$t.rom bs=256 seek=$((0x300100 / 256)) conv=notrunc status=none &&
  { $ISS --mac $t.rom --scsi-fsm -m 600000 > $t.iss 2>&1; true; } &&
  [ "$(hashes $t.iss | wc -l)" = $((NOPS / 64 + 1)) ] || { echo "run.sh: seed $1: no reference"; return 1; }
}

one() {
  local n=$1 t=build/t$1 o r
  shift
  o=$t.$(echo "$*" | tr -c 'a-z0-9\n' '_').out
  $CORE --mac $t.rom -m 600000 "$@" > $o 2>&1
  r=FAIL
  cmp -s <(hashes $t.iss) <(hashes $o) && grep -aq '^PASS' $o && r=PASS
  echo "$r seed $n $* $(grep -aoE '[0-9]+ loads and [0-9]+ stores' $o)"
  [ $r = PASS ]
}

fail=0
if [ $# -gt 0 ]; then
  rom "$1" && one "$@" || fail=1
else
  for n in ${SEEDS:-1 2 3 4 5 6 7 8 9 10 11 12}; do
    rom $n || { fail=1; continue; }
    one $n || fail=1
    one $n --win-lat 30 || fail=1
    one $n --win-lat 100 --nack-every 5 || fail=1
    one $n --win-lat 400 --snoop-every 700 || fail=1
  done
fi
exit $fail

#!/bin/bash
# run_mmio.sh: curio_mmio.m must pass, and each BUG_ knob must deadlock with the
# no-wait invariant removed (and fail the invariant with it).  CMurphi 5.4.9, not
# vendored: $CMURPHI (default ~/code/murphi/cmurphi).
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
CMURPHI=${CMURPHI:-$HOME/code/murphi/cmurphi}
B=$HERE/build
check() {   # NAME keep|noinv [KNOB]
  local n=$1 d=$B/$1
  mkdir -p $d
  cp $HERE/curio_mmio.m $d/$n.m
  [ -z "$3" ] || sed -i "s/^  $3: 0;/  $3: 1;/" $d/$n.m
  [ "$2" = keep ] || sed -i '/^invariant "a snoop never/,$d' $d/$n.m
  (cd $d && $CMURPHI/src/mu $n.m > mu.log 2>&1 && g++ -O1 -std=gnu++98 -w -o $n $n.cpp -I $CMURPHI/include)
  (cd $d && ./$n -m200 > run.log 2>&1 || true)
  printf '%-22s %s\n' $n "$(grep -E 'No error found|Deadlock|Invariant "|states,' $d/run.log | head -2 | tr -s '\t\n ' ' ')"
}
check ok keep
for k in BUG_ST_WAIT BUG_FULL_WAIT BUG_LD_HOLD BUG_NO_NACK; do
  check $k noinv $k
  check ${k}_inv keep $k
done

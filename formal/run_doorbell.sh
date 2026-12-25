#!/bin/bash
# run_doorbell.sh MODE -- check f2_doorbell.m with HOST_MODE=MODE (0 marker+compare, 1 last-data compare, 2 plain read-back)
HERE=$(cd "$(dirname "$0")" && pwd)
BUILD=${MURPHI_BUILD:-$HERE/build}
set -e
M=$1
N=f2_doorbell_m$M
D=$BUILD/$N; mkdir -p $D
sed "s/^  HOST_MODE: [0-9]*;/  HOST_MODE: $M;/" $HERE/f2_doorbell.m > $D/$N.m
grep -q "^  HOST_MODE: $M;" $D/$N.m
cd $D
rumur --threads ${THREADS:-6} --deadlock-detection off --counterexample-trace diff --max-errors 1 \
  --output $N.c $N.m > rumur.log 2>&1
cc -std=c11 -O3 -march=native -pthread -mcx16 -o $N $N.c >> rumur.log 2>&1
./$N > run.log 2>&1 || true
grep -E "^Status|No error|failed|eadlock|error:|states|cover" run.log | tail -6

#!/usr/bin/env python3
"""kansas_sample.py: RTL coverage of the Mac by sampling.

Each of --points random instruction counts in [--from, --to) is a run of
kansas_core: the ISS fast-forwards there with the board model (--ff), then the
RTL resumes from that state with the checker for --len retired instructions.
Every run gets its own copy of the hard disk (written in place); the copy is
deleted when the run ends.  Results go to <workdir>/results.tsv; per-point
logs stay in <workdir>/pNN.log.

  ./kansas_sample.py --workdir /mnt/ssd/somerset_mac/samples --points 16 \\
      --from 0 --to 8e9 --len 5e6 --jobs 8
"""
import argparse
import concurrent.futures as cf
import os
import random
import re
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROM = os.path.expanduser("~/mac-roms/960FC647 - Power Mac 8600 & 9600 (v2).ROM")
HD = "/mnt/ssd/somerset_mac/hd753_installed.img"


def run_point(args, n, ff):
    img = os.path.join(args.workdir, "p%02d.img" % n)
    log = os.path.join(args.workdir, "p%02d.log" % n)
    shutil.copyfile(args.hd, img)
    cmd = [os.path.join(HERE, "kansas_core"), "--mac", args.rom, "--hd", img,
           "--ff", str(ff), "-m", str(args.len)]
    if args.input:
        cmd += ["--input", args.input]
    try:
        with open(log, "w") as fp:
            subprocess.run(cmd, stdout=fp, stderr=subprocess.STDOUT, timeout=args.timeout)
        status = "TIMEOUT?"
    except subprocess.TimeoutExpired:
        status = "TIMEOUT"
    finally:
        os.remove(img)
    first_bad, ipc, pc = "", "", ""
    with open(log, errors="replace") as fp:
        for line in fp:
            if line.startswith("PASS"):
                status = "PASS"
            elif not first_bad and re.search(r"does not match|^FAIL|COSIM DESYNC|checker:|no retire in|kansas_soc:", line):
                first_bad = line.strip()
                status = "FAIL"
            m = re.search(r"ipc = ([0-9.]+)", line)
            if m:
                ipc = m.group(1)
            m = re.search(r"resuming at pc ([0-9a-f]+)", line)
            if m:
                pc = m.group(1)
    return n, ff, status, pc, ipc, first_bad


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--workdir", required=True)
    ap.add_argument("--points", type=int, default=16)
    ap.add_argument("--from", dest="lo", type=float, default=0)
    ap.add_argument("--to", dest="hi", type=float, default=8e9)
    ap.add_argument("--len", type=lambda v: int(float(v)), default=5000000, help="RTL instructions per point")
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--rom", default=ROM)
    ap.add_argument("--hd", default=HD)
    ap.add_argument("--input", help="a mac_board input script (both the fast-forward and the RTL run it)")
    ap.add_argument("--timeout", type=int, default=4 * 3600)
    args = ap.parse_args()
    os.makedirs(args.workdir, exist_ok=True)
    rng = random.Random(args.seed)
    points = sorted(int(rng.uniform(args.lo, args.hi)) for _ in range(args.points))
    out = os.path.join(args.workdir, "results.tsv")
    with open(out, "w") as fp:
        fp.write("point\tff\tstatus\tpc\tipc\tfirst_mismatch\n")
    n_fail = 0
    with cf.ThreadPoolExecutor(max_workers=args.jobs) as ex:
        futs = [ex.submit(run_point, args, n, ff) for n, ff in enumerate(points)]
        for f in cf.as_completed(futs):
            r = f.result()
            n_fail += r[2] != "PASS"
            print("p%02d ff %d %s pc %s ipc %s %s" % r, flush=True)
            with open(out, "a") as fp:
                fp.write("\t".join(str(x) for x in r) + "\n")
    print("%d of %d points failed; %s" % (n_fail, len(points), out))
    return 1 if n_fail else 0


if __name__ == "__main__":
    sys.exit(main())

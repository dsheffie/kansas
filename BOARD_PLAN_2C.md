# Board plan: the 53C94 in RTL (phase 2c)

**Run 2026-12-20: all passed, see "Results" at the end.**  Written 2026-12-19.  It needs the user's go-ahead and a
free board (root@192.168.1.6 is shared: Henry and Kodiak sessions use it too).

**Goal.**  Linux, NetBSD, Mac OS 7.5.3 and Rhapsody DR2 boot with the chip, its DMA
channel and the interrupt controller all in the SoC.  This is the first board run for
phases 2b and 2c and for the stwcx. fix, so a failure has three new suspects; the
A/B options below separate them.

## 1. Copy

| what | from | to (board) |
|---|---|---|
| bitstream | `~/fpga/ultra96v2-kansas/kansas_scsi_stwcx.bit` (md5 eb5656f745ac6786dc96a697d828fa4b) | `~/ppc/bits/` |
| ARM sources | kansas 7ab0104: `arm/`, `ultra96v2_driver/`, `somerset/*.cc *.hh *.h` | `~/ppc/kansas_scsi/` (new; keep `kansas_dma` as it is, to go back to) |
| ROMs, CDs, disks | already there from the phase 1 runs: check each md5 | `~/ppc/rhapsody_dr2`, `~/ppc/kansas_dma/run` |

The link is ~0.5 MB/s and the board's `/` is ~99% full: check `df` first, send any
image as a compressed sparse tar, and keep logs in `/var/volatile`.

## 2. Build (on the board)

    cd ~/ppc/kansas_scsi/arm && make SOMERSET=../somerset DRV=../ultra96v2_driver

Start from clean objects: stale ones after a header change have crashed before.  It
has been compiled and linked on the x86 host only, so this is its first ARM build.

## 3. Load

1. `dmesg | grep fpga_manager | tail -1` and `pgrep -l _arm`: someone else's bitstream
   or a running driver means stop and ask.
2. `~/fpga/fpga_load.sh ppc/bits/kansas_scsi_stwcx.bit "2c boots"` (it logs the load).
3. kansas_arm checks each block at start.  "no 53C94 in this bitstream", "no
   interrupt controller" or "no DBDMA engine" means the wrong or a stale bitstream.

## 4. Boots, in this order

Each adds one thing to the last, and nothing writes a disk until step 3.  Disks run
from copies in `/var/volatile`: the SD card has blocked for minutes and looked like a
SCSI stall.  One kansas_arm at a time; stop it with SIGINT by pid, never by killing a
pipe, so the report prints.

| # | OS | how | passes when |
|---|---|---|---|
| 1 | Linux, minimal board | `-f simpleImage.somerset.elf` | busybox prompt (core and stwcx. fix; no SCSI) |
| 2 | NetBSD 11.1 | `--mac ans1122.rom --cdr NetBSD-11.1-macppc.iso --nvram COPY --input in.txt` | sysinst's "Terminal type?" |
| 3 | Mac OS 7.5.3 | `--mac rom8600.rom --hd COPY` | Finder |
| 4 | DR2, watchdog kernel (`hd_lean2`) | `--mac rom8600.rom --cdr ... --hd COPY --nvram COPY --mouse-rel` | login window, then 30 min of /etc/daily with no SCSIWD stall line and no SCSI timeout |

Give every run `--fbdump`, and `--display :5` to watch it over VNC.  For step 4 also
give `--dumpram`: this kernel panicked once in four boots on the phase 1 bitstream,
cause unknown.  The same panic again is not evidence against 2c; note its pc
(0x500410 last time) and repeat.

If all four pass, boot each twice more, then leave DR2 overnight (8 h).

## 5. If one fails

Same bitstream and image, one option at a time; the first that works names the block:

    --scsi-model       the chip and its registers back in C++ (engine, interrupts in RTL)
    --dma-model        ... and the DMA channel in C++
    --gc-model         the chip and the interrupt controller in C++

`--dma-model` and `--gc-model` both imply `--scsi-model`.  If all of them fail, boot
`kansas_dbdma.bit` with `~/ppc/kansas_dma/arm/kansas_arm`, which has run all these
OSes, to rule out the board, the image and the core.

## 6. Measure: RTL chip against `--scsi-model`

Three boots each way for Mac OS and DR2, alternating, from a fresh copy each time.

* Wall time, instructions and cycles to the same screen (kansas_arm prints the last
  two when stopped; the script below reads them while it runs).
* The report's lines: window records and NACKed loads (both should fall), requests
  and bytes for the targets, line snoops.
* Disk throughput: duplicate one fixed large file in the Finder; `dd` in DR2 from the
  raw disk.
* DR2's kernel log: any timeout, reset or retry.

**Mac OS's interrupt rate.**  In co-sim one 12M-instruction window had 674 external
interrupts with the chip in RTL and 210 with the model (all exceptions: 4230 and
2271).  The driver polls the status 33 times and then waits for an interrupt; a poll
takes 23 cycles in the SoC and about 200 through the ARM, so the poll gives up more
often.  The question on the board is whether that costs anything:

* **No hardware counter counts interrupts or exceptions**, so the rate itself cannot
  be read.  PMU counter 12 (cycles outside ACTIVE: restarts, traps, serialization)
  is the nearest; compare it and IPC between the two runs over the same boot.
* It is harmless if the RTL run reaches the Finder no later and copies no slower.
* If it is slower, count interrupts properly: add two counters (external interrupts
  taken, the chip's rises) at the core's unused PMU selects 13 and 14.  That is an
  RTL change and another build, so it waits for a decision.

Snapshot while a run goes (reads only, apart from the PMU select, which nothing else uses):

    python3 - <<'PY'
    import mmap, os, struct, time
    fd = os.open('/dev/mem', os.O_RDWR | os.O_SYNC)
    m = mmap.mmap(fd, 4096, offset=0xa0050000)
    rd = lambda r: struct.unpack_from('<I', m, 4 * r)[0]
    def pmu(k):
        v = 0
        for half in (0, 1):
            struct.pack_into('<I', m, 4 * 0x24, (half << 5) | k)
            time.sleep(0.001)
            v |= rd(2) << (32 * half)
        return v
    print(time.time(), 'cycles', pmu(0), 'retired', pmu(1), 'outside', pmu(12))
    PY

## 7. Report

Per OS and mode: pass or fail, times, the report lines, screenshots.  Then update the
plan's "Left for 2c" and decide on phase 3.

## Results (2026-12-20, kansas_scsi_stwcx.bit)

* Linux to busybox; NetBSD 11.1 to sysinst 3 times; Mac OS 7.5.3 to the Finder 4
  times; DR2 to the login window 4 times, one of them followed by 30 min of
  /etc/daily (34 runs, 115 MB in, 157 MB out) with no SCSIWD stall, timeout or
  panic.  Another 3 + 3 boots of Mac OS and DR2 with `--scsi-model`, all good.
* NetBSD needs the ANS NVRAM image (nva2.bin): with nv_pristine.bin (DR2's
  nvramrc, another ROM) OF ends in DEFAULT CATCH.
* Means of 3 alternating boots each way, cycles since reset:

| | 53C94 in RTL | `--scsi-model` | |
|---|---|---|---|
| Mac OS, desktop rebuilt | 25.58G (256 s) | 25.93G (259 s) | -1.4% |
| DR2, login window | 6.73G (67 s) | 6.84G (69 s) | -1.7% |
| Mac OS, window records | 0.63M | 3.02M | |
| Mac OS, loads NACKed | 240 | 1.67M | |
| DR2, loads NACKed (whole run) | 0.24M | 12.7M | |

* So Mac OS's doubled interrupt rate costs nothing that shows: no counters needed.
* Not done: the overnight DR2 run, and timing a file copy or `dd`.

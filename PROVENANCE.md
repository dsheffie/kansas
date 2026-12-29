# Provenance: clean-room dbdma_engine.sv, gc_intc.sv, gc_sound.sv (Kansas)

Written 2026-12-27 by a Claude agent in a separate Kansas worktree (branch
cleanroom-rtl).  The earlier versions of these three files were derived from GPL-3
code (DingusPPC) and were deleted from the worktree before this work began; their
contents, the plan documents that described them, and DingusPPC itself were not
opened.  somerset's Mac board models (mac_*.cc / mac_*.hh; now in powermac-sim) were built and run as
black-box oracles only (tb/dbdma_tb, tb/gc_tb, tb/scsi_tb, and small probes that
call their public methods); their source was not read.

## Sources

| id | source |
|---|---|
| Q-DBDMA | QEMU hw/misc/macio/mac_dbdma.c and include/hw/ppc/mac_dbdma.h (MIT; header checked) |
| Q-PIC | QEMU hw/intc/heathrow_pic.c (MIT; header checked) |
| L-DBDMA | Linux 5.10 arch/powerpc/include/asm/dbdma.h: register offsets, bit names, descriptor layout (facts only) |
| L-AWACS | Linux 5.10 sound/ppc/awacs.h: AWACS register offsets and bit fields (facts only) |
| IF | the instantiating RTL and harnesses (rtl/curio_scsi.sv, curio_regs.sv, kansas_soc.sv, ncr53c94.sv; somerset dbdma_rtl.hh, scsi_rtl.hh, gc_rtl.hh, top.cc; tb/*.cc; arm/kansas_arm.cc) |
| TEST | test observation: the oracle's outputs in dbdma_tb / gc_tb / scsi_tb / probes |
| M-DBDMA | MAME src/mame/apple/dbdma.cpp, dbdma.h (BSD-3-Clause, R. Belmont; header checked) |
| M-GC | MAME src/mame/apple/heathrow.cpp, heathrow.h: macio_device / grandcentral_device (BSD-3-Clause, R. Belmont; header checked) |
| M-AWACS | MAME src/mame/apple/awacs_macrisc.cpp, .h (the PCI Macs' AWACS) and src/devices/sound/awacs.cpp, .h (the older byte-register AWACS; not used) (BSD-3-Clause, R. Belmont; headers checked) |

MAME files: mamedev/mame commit 48971e985f2864b47188130b35f3363df959f678
(2026-12-28), fetched with `gh api` (the source files, and MAME's docs/legal/BSD-3-Clause).
Used with dsheffie's permission (2026-12-28) to port or translate logic, with attribution.

Probes (scratch programs, kept locally, not in the repo): gcprobe.cc,
gcprobe2.cc (the interrupt controller through mac_board_t::gc_irq/st/ld and its
gc_int_* fields), awprobe.cc (AWACS registers through st/ld at GC+0x14000, and
mac_board_t::snd_rate()).  Each calls public methods of a built model and prints
what comes back; none reads model source.  dbprobe.cc (2026-12-28) does the same
for one DBDMA channel (mac_dbdma_t::reg_write/reg_read/set_stat/xfer_retry): pause,
stop, WAKE, CommandPtr and descriptor-rewrite corners.

## dbdma_engine.sv

| behaviour | source |
|---|---|
| register offsets 00 control, 04 status, 0c CommandPtr, 10/14/18 interrupt/branch/wait select; status bits RUN 15, PAUSE 14, FLUSH 13, WAKE 12, DEAD 11, ACTIVE 10, BT 8, s7-s0 | L-DBDMA |
| descriptor layout (reqCount, command, address, cmdDep, resCount, xferStatus; little-endian); command field cmd[15:12], key[10:8], i[5:4], b[3:2], w[1:0] and the encodings of OUTPUT_MORE..STOP, NEVER/IFSET/IFCLR/ALWAYS | L-DBDMA |
| ChannelControl: mask in [31:16], value in [15:0]; RUN set starts, RUN clear stops and clears DEAD; PAUSE copied; ACTIVE follows | Q-DBDMA (dbdma_control_write), refined by TEST below |
| CommandPtr write ignored while ACTIVE, low 4 bits cleared | Q-DBDMA (dbdma_write), M-DBDMA (cmdpointer_w) |
| a CommandPtr write to an inactive channel with no command under way makes the next activation fetch there | M-DBDMA (cmdpointer_w fetches at once); TEST (dbdma_tb seed 30) |
| command end order: wait condition, then write-back of resCount/xferStatus, then interrupt condition, then branch or CommandPtr+16 | Q-DBDMA (dbdma_end, nop) |
| condition: (s & mask) == (value & mask) from the select register, 8-bit fields | M-DBDMA (test_condition), Q-DBDMA (conditional_*), TEST |
| quad size from reqCount[2:0] (4 if bit 2, 2 if bit 1, else 1), address aligned to it; no branch | Q-DBDMA (channel_run) |
| unknown command: DEAD, ACTIVE cleared, no interrupt | Q-DBDMA (kill_channel), M-DBDMA (process_commands default), TEST |
| STOP: ACTIVE cleared, CommandPtr stays | Q-DBDMA (stop) |
| ARM command protocol, stat0..5 meanings, staging buffers, ops 40/44/48, quad data byte order towards the board (size 4) | IF (dbdma_rtl.hh, scsi_rtl.hh) |
| device stream / quiet / in_want / out_want handshake | IF (ncr53c94.sv w_settled, in/out ports) |
| DREQ is status bit 5 in the RTL-device mode | IF (tb/scsi_tb.cc comments) |
| memory map: ROM at 0xffc00000-0xffffffff is at ROM_DDR; RAM below PPC_RAM_TOP; a quad outside RAM is the ARM's | IF (top.cc ddr_byte, dbdma_tb.cc) |
| xferStatus shows the command's own BT (decided before the write-back); BT cleared at the next fetch | TEST (dbdma_tb seed 1) |
| NOP writes xferStatus only (resCount untouched); quads write resCount = reqCount; LOAD_QUAD writes cmdDep, zero-extended | TEST |
| LOAD_QUAD of a device register: the ARM's value goes into cmdDep as it is (size 4) | TEST |
| FLUSH: an active INPUT writes resCount/xferStatus (FLUSH set in it) back; not for OUTPUT, not when inactive; FLUSH never visible in ChannelStatus afterwards | M-DBDMA (control_w), TEST (dbdma_tb, scsi_tb) |
| a CommandPtr write while paused does not drop the command under way; it completes at the address it was fetched from, then goes on from the new CommandPtr+16 | TEST |
| WAKE does not refetch a command under way; it refetches at a STOP | TEST |
| clearing RUN raises the current command's interrupt condition if the channel was active | M-DBDMA (control_w, transfer commands), TEST |
| clearing PAUSE sets ACTIVE even with RUN clear; RUN set while PAUSE starts nothing; an s-bit-only write leaves ACTIVE | TEST |
| a ChannelControl write that clears RUN leaves PAUSE as it is once the channel has fetched any command (seed 23; dbprobe A1-A6, P, Q, R) | TEST |
| a data command's i, b and w bits and its cmdDep are taken from the descriptor as it is in memory when the transfer ends (read again at the end, and again after each wait); count and direction stay as fetched | TEST (dbdma_tb seeds 20, 30; dbprobe X1-X4) |
| a waiting command re-checks its wait condition on op 44 (device retry), on a ChannelControl write of s7-s0, and on activation; not on op 40 | TEST |
| quiet is low during a device-register quad (else the 53C94 ends a command with bytes still in its FIFO) | TEST (scsi_tb seed 1 step 521) |

## gc_intc.sv

| behaviour | source |
|---|---|
| registers events/mask/clear/levels at +0x20..0x2c, interrupt = events & mask, event latched on a rising level | Q-PIC (heathrow_set_irq, heathrow_check_irq), M-GC (macio_r/w, set_irq_line, recalc_irqs), IF (kansas_soc.sv regno) |
| ARM ops 0-4, order within a cycle (ARM op, device raise/drop, CPU store; loads see the cycle's start), two-cycle CPU access | IF (gc_rtl.hh, tb/gc_tb.cc) |
| events read as events & mask; clear reads 0; writes to events/levels ignored | TEST (gcprobe) |
| levels read with bit 11 always 1 | TEST (gcprobe2: every bit, levels 0 reads 0x800) |
| sources 0-10 are pulses: a clear of one also drops its level (in the bit-31 mode a level still high relatches) | M-GC (macio_w 0x28, DMA_IRQ_MASK 0x7ff), TEST (gcprobe2) |
| mask bit 31 ("68k-style" mode, named in gc_rtl.hh): falling edges latch events too; a clear with bit 31 clears all events (only) | M-GC (set_irq_line, macio_w), TEST (gcprobe, gcprobe2, gc_tb seed 1) |
| in the other mode clear bit 31 is ignored | TEST (MAME clears event 31) |

## gc_sound.sv

| behaviour | source |
|---|---|
| AWACS register offsets (0x00 control, 0x10 codec control, 0x20 codec status, 0x30 clip count, 0x40 byte swap), the rate field control[10:8], NEWECMD bit 24, status fields (valid 22, revision 15:12, manufacturer 11:8) | L-AWACS |
| rate code -> 44100, 29400, 22050, 17640, 14700, 11025, 8820, 7350 Hz | M-AWACS (write_macrisc: 22.5792 MHz / {512, 768, 1024, 1280, 1536, 2048, 2560, 3072}), L-AWACS, TEST (mac_board_t::snd_rate) |
| codec status reads 0x00403100 (ready 22, revision 3, manufacturer 1) | TEST (awprobe); field positions M-AWACS, L-AWACS; MAME's AWACS reads revision 2 (0x00402100) |
| capture ring at CAP_PA, status word {bytes[31:4], rate code, quad asked} | IF (kansas_arm.cc snd_drain, top.cc) |
| a register sixth word (0x50) | IF (kansas_soc.sv decodes 0x00-0x50); kept as storage: guess |
| control readback = the value written; NEWECMD reads 0 (the codec takes a command at once); clip count reads 0; byte-swap bit kept and applied to the capture; register 5 kept | guess (behaviour of real hardware not settled by a document here); see "quirks" for the model's readback |
| the sink: 4 bytes (one 16-bit stereo frame) per sample period, credit capped at two frames, the ring written a 16-byte line at a time | IF (kansas_arm.cc reads s16 stereo big-endian lines) + guess for the pacing details |
| channel 8 is a dbdma_engine in the RTL-device mode with no ARM: a device-register quad sets status[0] and the channel waits | IF (status comment in kansas_soc.sv) |

## THIRD_PARTY
No code was copied.  dbdma_engine.sv follows the order of operations and the
ChannelControl rules of QEMU's mac_dbdma.c, and gc_intc.sv the edge-latch and
interrupt rule of QEMU's heathrow_pic.c; both files are MIT-licensed.  Their
notices, should the project want to carry them:

    hw/misc/macio/mac_dbdma.c -- PowerMac descriptor-based DMA emulation
    Copyright (c) 2005-2007 Fabrice Bellard
    Copyright (c) 2007 Jocelyn Mayer
    Copyright (c) 2009 Laurent Vivier
    (the file also credits parts from linux-2.6.28 arch/powerpc/include/asm/dbdma.h,
    Copyright (C) 1996 Paul Mackerras, and from mol 0.9.71, Copyright (C) 1998-2004
    Samuel Rydh)

    hw/intc/heathrow_pic.c -- Heathrow PIC support (OldWorld PowerMac)
    Copyright (c) 2005-2007 Fabrice Bellard
    Copyright (c) 2007 Jocelyn Mayer

    Permission is hereby granted, free of charge, to any person obtaining a copy
    of this software and associated documentation files (the "Software"), to deal
    in the Software without restriction, including without limitation the rights
    to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    copies of the Software, and to permit persons to whom the Software is
    furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in
    all copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
    SOFTWARE.

MAME (BSD-3-Clause).  No MAME code was copied (it is C++; the RTL is a state
machine of its own), but behaviour was taken from it, as listed in the tables
above (M-DBDMA, M-GC, M-AWACS), and each of the three .sv headers carries this
notice:

    MAME, mamedev/mame commit 48971e985f2864b47188130b35f3363df959f678
    src/mame/apple/dbdma.cpp, dbdma.h; src/mame/apple/heathrow.cpp, heathrow.h;
    src/mame/apple/awacs_macrisc.cpp, awacs_macrisc.h
    license:BSD-3-Clause
    copyright-holders:R. Belmont

    Redistribution and use in source and binary forms, with or without
    modification, are permitted provided that the following conditions are
    met:

    1. Redistributions of source code must retain the above copyright
       notice, this list of conditions and the following disclaimer.

    2. Redistributions in binary form must reproduce the above copyright
       notice, this list of conditions and the following disclaimer in the
       documentation and/or other materials provided with the distribution.

    3. Neither the name of the copyright holder nor the names of its
       contributors may be used to endorse or promote products derived from
       this software without specific prior written permission.

    THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS
    IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED
    TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A
    PARTICULAR PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL THE COPYRIGHT
    HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
    SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED
    TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
    PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF
    LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING
    NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
    SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

(src/devices/sound/awacs.cpp/.h were also fetched and read; they model the older
byte-register AWACS and nothing from them is used.)

The Linux headers (GPL) were used only for register offsets and bit names, which
are facts; no code from them is in the RTL.

## What was not clean (exposure)
- A web search for the CHRP book returned, among its summaries, a line saying a
  DingusPPC header (devices/common/dbdma.h on git.applefritter.com) credits the
  CHRP document.  The link was not opened; no code was shown.
- A web search result led to "PowerMacintosh 8500/7500 ERS" (Apple, 1995) on
  tinkerdifferent.com.  It was downloaded and its text grepped before noticing it
  is marked "NOTICE OF PROPRIETARY PROPERTY ... maintain this document in
  confidence".  Seen: the Grand Central register window (0xF3000000-0xF301FFFF),
  the Bandit config-address locations, the interrupt-wiring figure and table
  (external interrupts 1-10), a list of Grand Central features (10 DBDMA channels,
  AWACS) and the 22.579 MHz audio clock.  Nothing from it is used (the same facts
  are in the instantiating RTL); the copy was deleted.
- The scratchpad shared with the coordinating session holds Verilator outputs of
  the old engine (socvh/k/tb/obj_dbdma/...); only their file names were seen, in a
  `find` listing.
- somerset-cleanroom's dbdma_rtl.hh, scsi_rtl.hh and gc_rtl.hh (the ARM-side
  harnesses) were read during the first pass (2026-12-27), when the brief allowed
  them as interface code.  The later brief (2026-12-28) puts *_rtl.hh off limits;
  they were not opened again.  What came from them is the interface (ops, stat
  words, staging addresses), marked IF above.
- The task brief and the harness comments (dbdma_rtl.hh, scsi_rtl.hh, tb/*.cc)
  were written by sessions that had read the old code and the models; they carry
  interface facts (ops, stat words, staging, DREQ in bit 5, "68k-style mode") and
  some behaviour notes (e.g. "WAKE while paused" in dbdma_tb.cc).
- A language model may have seen DingusPPC or similar code in training; that
  cannot be ruled out.

## What is a guess
- AWACS: readback of codec control/byte-swap/register 5, NEWECMD reading 0, clip
  count 0, the sink's pacing and two-frame credit cap.  Not settled by a document
  or a test (no sound testbench exists).  Control readback follows MAME.
- DBDMA: LOAD_QUAD of a device register of size 1 or 2 (the tests only do size 4);
  KEY values (ignored: every key is treated as stream/system); quads to the ROM go
  to the ARM; a descriptor or INPUT buffer outside RAM is not written; DMA from
  the ROM mirror is supported (seen in the boot: the chime's descriptors are in
  the ROM at 0xffe00020).
- gc_intc: whether a mask write itself latches anything (not observed: assumed no).

## MAME and the oracle
Each behaviour the RTL reproduces from the oracle (somerset's board model, run as
a black box) on purpose, against what MAME does and what Linux's headers imply.
Linux asm/dbdma.h and sound/ppc/awacs.h only name registers and bits: they imply
none of these corner rules, except where noted.  Where MAME and the oracle differ
the RTL keeps the oracle's behaviour (the testbenches compare against it) and the
item is listed for dsheffie under "to decide".

| behaviour (RTL = oracle) | MAME | agree? |
|---|---|---|
| select conditions use 8-bit mask/value fields | test_condition: mask = (sel >> 16) & 0xff | yes |
| a reserved command: DEAD, ACTIVE cleared, no interrupt | process_commands default | yes |
| clearing RUN on an active channel raises the i-condition interrupt of the command under way (any command, e.g. a waiting NOP or a device quad) | control_w: yes, for transfer commands only | yes for transfers; other commands untested against MAME's rule |
| clearing RUN does not write the command's resCount/xferStatus back (dbprobe E) | control_w writes {status or ACTIVE, residual} back for an active transfer | **no** |
| FLUSH on an active INPUT writes {status with FLUSH, residual} back; FLUSH never stays set | control_w: same | yes |
| a CommandPtr write to an inactive channel with no command under way: the next activation fetches there | cmdpointer_w fetches at once | yes |
| a CommandPtr write while paused (a command under way): the command completes at its old address, the next one is CommandPtr + 16 | cmdpointer_w drops the old command and fetches the new one | **no** |
| clearing PAUSE with RUN clear sets ACTIVE and the command runs on (dbprobe F, A6) | control_w: RUN clear always clears ACTIVE | **no** |
| a ChannelControl write that clears RUN keeps PAUSE once a command has ever been fetched, even with PAUSE in the mask | control_w applies the mask: PAUSE follows the written value | **no** |
| RUN set while PAUSE is set fetches nothing; the command left over from before the stop resumes when PAUSE clears | control_w: a RUN rising edge fetches at CommandPtr, whatever PAUSE | **no** |
| a data command's i/b/w and cmdDep are read again from memory when it ends (a rewritten descriptor decides with its new bits) | uses the copy fetched at the start | **no** |
| a waiting command re-checks on op 44 (device retry), on a ChannelControl write that changes s7-s0, and on activation; not on a device status change (op 40); WAKE does not release it (dbprobe D) | check_wait on every ChannelControl write and on every device status-bit change (status_bit_w); WAKE releases a wait | **no** |
| levels (GC + 0x2c) reads with bit 11 set | macio_r returns the levels as they are | **no** |
| GC bit-31 mode: every level change latches an event; a clear with bit 31 sets events to 0 and nothing else; a clear of DMA bits drops their levels and relatches a level still high | set_irq_line / macio_w 0x28: same | yes |
| GC other mode: a falling edge leaves the event; a rising edge on a level already high leaves it | set_irq_line clears the event on a falling edge (and on a raise of a level already high) | **no** |
| GC other mode: clear bit 31 is ignored | macio_w: events &= ~data, so it clears event 31 | **no** (source 31 is unused here) |
| AWACS control reads back what was written (the RTL); the oracle reads it byte-reversed | awacs_macrisc read_macrisc returns m_snd_control as written | MAME agrees with the RTL, not the oracle; no test covers AWACS readback, so the RTL keeps MAME's behaviour |
| AWACS codec control reads the stored command with bit 24 (NEWECMD) 0 | reads 0 | **no** (the oracle reads the stored value, byte-reversed) |
| AWACS codec status 0x00403100 (revision 3) | AWACS 0x00402100 (revision 2); MAME's Screamer is revision 3 | **no** |
| AWACS byte-swap register: kept, bit 0 swaps the capture | ignored | **no** (Linux awacs.h names the register only) |
| AWACS rate table 44100 .. 7350 Hz | 22.5792 MHz / {512 .. 3072}: same | yes |

### To decide (dsheffie)
1. Stop (RUN cleared): write xferStatus/resCount back (MAME) or not (oracle)?
2. CommandPtr written while paused mid-command: abandon the command (MAME) or let it
   finish at the old address (oracle)?
3. PAUSE cleared with RUN clear: stay inactive (MAME) or run on (oracle)?
4. A RUN-clearing write with PAUSE in the mask: clear PAUSE (MAME) or keep it
   (oracle)?
5. RUN set while paused: fetch at CommandPtr (MAME) or resume the old command
   (oracle)?
6. A descriptor rewritten under way: decide with the fetched copy (MAME) or with
   memory's current bits (oracle)?
7. Wait re-check: on any status change and on WAKE (MAME) or only on device retry,
   s-bit writes and activation (oracle)?  The RTL-device mode already re-checks
   every cycle, as MAME would.
8. GC levels bit 11: raw (MAME) or forced to 1 (oracle)?
9. GC native mode: does a falling edge (or a repeated raise) clear the event
   (MAME) or not (oracle)?
10. AWACS: codec control readback (0 in MAME), codec revision 2 or 3, the byte-swap
    register.

Each item is a few lines in the RTL, marked TEST where it follows the oracle.

## Test results (2026-12-28, after the MAME pass)
- tb/dbdma_tb SEED 3000: seeds 1-30 all pass (each ~19.2k-20.0k descriptors,
  ~49k-54k stimuli, ~4.2k-4.4k interrupts, ~1.7k-1.9k register quads); a second
  sweep of seeds 1-60 also passed 60/60.  Seeds 23 and 30, which failed before, now pass.
  (The stimulus depends on the engine's timing, so the counts move a little
  from build to build.)
- tb/gc_tb SEED (3M cycles): seeds 1-10 pass.
- tb/scsi_tb SEED 20000: seeds 1-15 pass.
- kansas_core rebuilt (26m47s).  --mac pm8600.rom --hd (sparse copy), --ff at the same 21
  points as before (seeds 7 and 8 of Python's random, in [2e8, 8e9)), 5M
  instructions each (one 2M at 1e9): 21 of 21 PASS; two of them (3052373551,
  4379879633) ran SCSI DMA through the RTL engine (20703 and 18320 DMA
  accesses).  (Logs kept locally.)
- From reset, 90M instructions (180541810 cycles): PASS; sound out captured
  158752 bytes at 22050 Hz, byte-identical to the board model's capture
  over that length and to the pre-MAME RTL capture.
- sv2v of each file (gc_sound with dbdma_engine): no errors.  verilator
  --lint-only -Wall on dbdma_engine.sv: unused-bit warnings only.

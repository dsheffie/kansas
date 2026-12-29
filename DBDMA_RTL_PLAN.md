# Grand Central DBDMA (then the 53C94) in RTL -- plan

> **Note (2026-12-28):** this is the design history of the first DMA, interrupt
> and sound RTL. The first versions of `dbdma_engine.sv`, `gc_intc.sv` and
> `gc_sound.sv` were written from the DingusPPC-derived C++ models this plan
> describes; they have been replaced by a clean-room rewrite; see `PROVENANCE.md`. The contracts,
> phases and test results below still describe the interfaces and the
> 53C94 work, but where this document describes the old engine's internals,
> the current RTL may differ.

dsheffie 2026-12-18: "yes write the plan".  Status
(2026-12-19): phases 0 and 1 done, Curio's DMA engine runs on the FPGA.  Next is
phase 2, the 53C94: dsheffie chose to finish SCSI (depth first) before the other
DMA channels, so the old phases 2 and 3 swapped.

## Why

Kansas today is the ES40 split (README): the core and its caches are RTL, and
every Mac device is the C++ board model on the ARM, reached through
`arm_window`.  Rhapsody DR2 on the board (2026-12-18) showed what that split
costs for DMA devices.  None of these problems exist on the ISS:

* **Time is wall clock.**  The models were written for instruction-counted
  time.  A sequencer chain anchored at `now()` stretched one step per
  `mac_tick`, so the MESH probe failed (fixed with `cb_time`, uncommitted
  somerset).
* **DMA coherence is a software protocol.**  Every DBDMA descriptor fetch,
  buffer move and status write-back goes through kansas_arm's
  `dma_rd_ready` / `g_out_pending` / `g_out_clean` snoop bookkeeping plus a
  1 µs retry timer.  The surviving bug: about 2 in 15 boots, Open Firmware
  polls RAM for 6-8 s after a 53C94 disconnect (no device loads at all) and
  then resets the bus.  The suspect is a late or lost DBDMA status write-back.
* **Every chip register access is an ARM round trip** of about 1-2 µs (about
  17 µs with SCSI_DBG on).  OF's disconnect-to-next-command step takes about
  100 ms on the board and 0.4 ms on the ISS.

Henry (IP22) already solved this class of problem: the DMA engine is RTL, it
masters DRAM with the L2 snooped around each access, and the ARM only stages
sectors.  This plan applies the same split to Kansas, starting with DBDMA.

## Before / after (FPGA)

Motherboard partitioning: `figs/board_partition.png`.  Rendered: `figs/before.png`, `figs/phase1.png`, `figs/phase3.png` (sources `figs/*.dot`; `dot -Tpng -Gdpi=130 X.dot -o X.png`).

### Before (today)

```
 Zynq PL (kansas_soc)                                          Zynq PS (ARM, kansas_arm)
 +--------------------------------------------------------+    +------------------------------------+
 |  core_l1d_l1i (somerset core, L1I/L1D, inclusive L2)   |    |  mac_board_t (C++ board model)     |
 |     |  c_req (16B line bus, PA)          ^ snoop port  |    |   Grand Central int ctl            |
 |     v                                    |             |    |   DBDMA x6 (mac_dbdma.cc)  <-----+ |
 |  PA decode                               |             |    |   53C94 / MESH (mac_scsi.cc)     | |
 |   RAM/ROM/VRAM --------------------------+--> lane 0 --+--> |   MACE, ESCC, Cuda, SWIM3, AWACS | |
 |   everything else (GC, Curio, MESH, ...)              |  |  |   disks/CD images  <-------------+ |
 |        |                                 |             |  |  |                                    |
 |        v                                 |             |  |  |  win_service_one: one record per  |
 |  arm_window: 16B record per access ------+--> lane 1 --+--+->|   MMIO access (1-2 us each)        |
 |   (stores posted, loads held for answer) |   staging   |  |  |                                    |
 |                                          |             |  |  |  DMA: dma_wr / dma_rd_ready queue |
 |  arm_snoop <-- ARM doorbell: WBINV one line            |  |  |   -> snoop_line() per 16B line     |
 |                                                        |  |  |   -> write DDR directly            |
 |  ext_irq  <-- ARM (Grand Central's output)             |  |  |                                    |
 +--------------------------------------------------------+  |  +------------------------------------+
                                                             v
                                                     DDR (guest RAM, ROM, VRAM, staging)
```

Every DBDMA descriptor word, data byte and status write is done by the ARM
straight into DDR, bracketed by per-line snoop doorbells.

### After (phase 1: the DBDMA engine in RTL, Curio channel first)

```
 Zynq PL (kansas_soc)                                                     Zynq PS (ARM)
 +------------------------------------------------------------------+    +-------------------------------+
 |  core_l1d_l1i                                 L2 snoop port       |    |  mac_board_t                  |
 |     | c_req                                        ^              |    |   GC int ctl (phase 1)        |
 |     v                                              |              |    |   53C94 / MESH models         |
 |  PA decode                                    snoop arbiter       |    |   other DBDMA channels (C++)  |
 |   RAM/ROM/VRAM ------------------+               ^      ^         |    |   disks/CD images             |
 |   everything else                |               |      |         |    |   gives the engine commands   |
 |                                  |  +-- cmd/stat |   arm_snoop    |    |   (AXI regs), stages the      |
 |        |                         |  v            |                |    |   device's bytes, sets its    |
 |        |                         | +----------------------------+ |    |   status bits, raises its     |
 |        |                         | | dbdma_engine (NEW)         | |    |   interrupt                   |
 |        |                         | |  channel ctx: ctl/status,  | |    |                               |
 |        |                         | |  cmd_ptr, int/br/wait sel  | |    |                               |
 |        |                         | |  FSM: FETCH -> EXEC ->     | |    |                               |
 |        |                         | |    FINISH (wb status)      | |    |                               |
 |        |                         | |  one byte mover            | |    |                               |
 |        |                         | +----------------------------+ |    |                               |
 |        |                         |    | guest side     | device   |    |                               |
 |        |                         |    v                | side     |    |                               |
 |        |                         | dma_snoop_shim      |          |    |                               |
 |        |                         | (Henry: PRE WBINV,  |          |    |                               |
 |        |                         |  FWD, POST DROP)    |          |    |                               |
 |        |                         |    |                v          |    |                               |
 |        |                         v    v         staging bufs <----+----+-> ARM fills/drains           |
 |        |                    mem_arbiter (Henry)      (lane 0)    |    |                               |
 |        |                     core : DMA weighted         |        |    |                               |
 |        v                          |                      |        |    |                               |
 |  arm_window ----------------------|----------------------+--------+--> win_service_one (non-DMA     |
 |                                   v                      |        |      devices, chip registers)    |
 |  ext_irq <-- ARM (GC)          lane 0                    |        |                                  |
 +-----------------------------------|----------------------|--------+                                  |
                                     v                      v                                          |
                                   DDR (guest RAM ...)    DDR staging                                  |
```

Descriptor fetch, data moves and status write-back become ordered DRAM
accesses from one RTL master, snooped by the L2 exactly as Henry's are.  The
ARM never touches guest RAM for this channel, so `dma_rd_ready`, the snoop
queue and the retry timer go away for it.

### After (phases 2 and 3: the 53C94 and every channel in RTL)

```
  core --> PA decode --> Curio 53C94 regs (RTL, MAME-structured FSM)
                               | DREQ/DACK, phase           ^ irq --> GC (RTL, phase 2)
                               v                            |
                         dbdma_engine (all GC channels) ----+
                               | guest side                  | target side
                               v                             v
                     dma_snoop_shim -> mem_arbiter -> DDR    target mailbox + sector staging
                                                                  ^
                                                                  | CDB in, status/sense out,
                                                         ARM: disk/CD images only (Henry's split)
```

## Phases

Each phase ends with a co-sim match (tb/kansas_core vs the ISS) and FPGA
boots of DR2, Mac OS 8 and NetBSD/macppc before moving on.

### Phase 0: interface and reference (C++ only)

1. Freeze the reference behavior.  `mac_dbdma.cc` is already a clean
   fetch / execute / finish loop.  Document its deviations from DingusPPC (the
   wait-condition stall, key > 0, DEAD) and cross-check the command semantics
   against QEMU's `mac_dbdma.c` (dingusppc-models-suspect: don't trust one
   source).
2. Define the ARM <-> RTL device-side contract for a channel, modeled on
   Henry's `docs/arm-device-protocol.md` and `scsi_stage.sv`:
   * **INPUT** (device -> memory): the ARM stages N bytes as 16B beats in the
     staging ring and posts {count, seq}.
   * **OUTPUT** (memory -> device): the engine stores beats to staging and
     posts completions the ARM drains.
   * **Device status bits** (DBDMA status [7:0], used by the wait/branch/
     interrupt selects; the model's `set_stat`) are an ARM-written register.
   * **IRQ**: a per-channel pending bit the ARM reads and folds into
     `gc_int_events`, until the GC interrupt controller moves to RTL (phase 2).
3. Split `mac_dbdma_t` at that same contract in C++.  The ISS keeps its
   model; kansas_arm talks to the RTL engine for the channels that are RTL.
   This lets channels move one at a time.

### Phase 1: dbdma_engine, Curio channel (ch 0)

* `rtl/dbdma_engine.sv`: one channel context (ChannelControl/Status, CommandPtr,
  IntSelect, BranchSelect, WaitSelect) plus the FSM:
  * **FETCH:** one 16B line, the descriptor, little-endian fields.
  * **EXEC:** INPUT/OUTPUT_MORE/LAST through the mover; STORE/LOAD_QUAD; NOP;
    STOP.
  * **FINISH:** evaluate wait, then branch, then interrupt; write back
    res_count and xferStatus.
  * Completion and IRQ only after the shim's POST of the last write (D2).
* The mover: reuse Henry `dma_engine.sv`'s rotate + lane-mask byte mover
  (guest side byte-aligned, staging side 16B-aligned).
* Memory: Henry's `dma_snoop_shim.sv` and `mem_arbiter.sv`, unchanged, in
  front of lane 0.  The core becomes master 0 of the arbiter.  The L2 snoop
  port gets a 2-way arbiter: arm_snoop and the DMA shim.
* Decode: unchanged.  Channel 0's registers stay in the window and the ARM
  hands them to the engine (see "The contract as built").
* kansas_arm: channel 0 goes through the new contract; the other channels keep
  `mac_dbdma_t` and the snoop path.
* **Done when:**
  * co-sim matches over a DR2 boot;
  * the DR2 OF-stall hunt shows 0 in 20 boots;
  * Mac OS 7.5.3 and NetBSD boot (this plan said Mac OS 8: there is no image);
  * WNS is >= 0 at the current clock.

### Phase 2: SCSI, depth first

**2a. Restructure the C++ 53C94** (`sc53c94_t`), simulator only.  **Done 2026-12-19**
(somerset a6a8754: `mac_53c94.cc`, `ppc_iss --scsi-fsm`, `--scsi-log`):

1. Record a reference first: every 53C94 register access, interrupt edge and
   DREQ edge, from each OS we boot.
2. Rewrite it in MAME `ncr53c90.cpp`'s structure, with the target behind the
   same interface the ARM will provide:
   * explicit state enum;
   * beats of up to the 16 byte FIFO at 10 MB/s, the counts exact to the byte
     (not a REQ/ACK per byte: the RTL's target is a staging buffer);
   * the queued command released on the interrupt-status read;
   * sequence step on failure;
   * selection timeout = 8192 x STO x CCF.
3. **Done when** Mac OS, DR2, MOSXS, NetBSD and AIX boot as far as before, and
   every difference in the register traffic is explained.

Result: all six boot as far.  Mac OS (CD) and NetBSD traffic is identical; the
others differ in the number or order of CDBs, put down to the data now taking
time (not traced CDB by CDB).  A short INQUIRY now leaves its residual count
(`sc53c94_t` claimed the whole length).  Not exercised by any boot: parity
errors, a target disconnecting mid transfer, some pad and select-with-ATN3
commands; 2c's random-traffic testbench has to cover them.

**2b. Grand Central's interrupt controller in RTL:** events/mask/levels/clear,
about 100 lines.  The ARM-modeled devices raise their levels through a doorbell;
the RTL devices wire in directly.  This drops the `mac_tick` `REG_EXT_IRQ` copy.
It comes before the chip so that the 53C94's interrupt never goes through the ARM.

Contract as built (`rtl/gc_intc.sv`, `somerset/gc_rtl.hh`):

* **One order for everything.**  A 4-byte access to GC + 0x20..0x2c is decoded in
  the SoC only while the ARM has consumed every window record (`win_drained`);
  otherwise it is a window record like any other, and the ARM passes it on as an
  operation.  The ARM writes a record's operations before it consumes the record.
  So if the CPU reads an interrupt status out of a device and then clears the GC
  event, the level has already dropped; if it writes a device and then reads GC,
  the read is served behind the write.  Other sizes always take the window.
* **No new way to deadlock.**  A register access decoded in the SoC completes in
  3 cycles and waits for nothing.  One that cannot is a posted store or a NACKable
  load, as before.
* **The ARM's operations**, {data, then {seq[23:0], op}}: raise, drop, mask,
  clear, set events (for `--ff`).  Edges are sent, not a copy of the levels: the
  CPU's clear drops level bits 10:0 in the controller, so the ARM does not know
  them.  In one cycle the order is ARM, RTL devices, CPU.
* **Data before its interrupt.**  A raise waits in `gc_rtl_t` until the DMA queue
  and the DBDMA engine are empty, as the old ext_irq did.  A drop goes at once,
  unless a raise of the same bit waits.  The engine's own interrupt is a wire
  (bit 0), pulsed when its last write is visible.
* **Bytes.**  The registers are little-endian: bus lanes are the value, no swap.
* **AXI:** write 0x1a gc_base (0 = not set: all accesses take the window), 0x1b
  data, 0x1c cmd; read 0x31 events, 0x32 mask, 0x33 levels.  kansas_arm writes and
  reads back the mask to see that the bitstream has the controller.
* `--gc-model` (kansas_arm, kansas_core) keeps the C++ controller and `ext_irq`,
  which the minimal (Linux) board also uses.

Tests (2026-12-19):

* `tb/gc_tb SEED CYCLES`: `gc_intc.sv` under `gc_rtl.hh` against the board model,
  state, pin and loads compared every cycle.  24 seeds x 3M cycles pass; three
  planted bugs are caught.
* A directed whole-SoC test: a fake ROM with 2000 random 53C94 and GC accesses,
  a hash of everything read compared with the ISS.  12 seeds x 4 window latencies
  (0 to 400 cycles, NACKs, snoops) match; consuming records too early is caught.
* `kansas_core` windows of Mac OS, DR2 and NetBSD against `--gc-model`.  The busiest
  Mac OS window (CD boot, 15M instructions) takes the same 35410 exceptions and the
  same GC accesses, in 4% fewer cycles at `--win-lat 100`.  The ISS takes interrupts
  on the RTL's word, so a lockstep PASS does not show that they work: compare the
  exception counts.
* Not covered: NetBSD's kernel using the controller (the windows are before it).
* `--win-lat N` (kansas_core) is new: without it the test's ARM answers at once and
  no GC access ever takes the window.
* FPGA build (`kansas_gcintc.bit`, not loaded yet; also the first with somerset
  97c4100's LSU age matrix): WNS +0.083 ns (was +0.154), LUTs 85.3% (was 84.4%), no
  latches.  The worst path is in the L1D, not in this.

**2c. The 53C94 in RTL,** a transliteration of 2a:

* Initiator mode only: the DR2 driver disables disconnect, tagged queuing and
  sync, so reselection and synchronous transfer come later if an OS needs them.
* DREQ/DACK connects to dbdma_engine's device side on chip.
* Direct decode of the chip's and channel 0's registers.  They move together,
  because drivers rely on the order of accesses to the two.  A register store
  must complete without waiting for the engine: the L2 takes no snoop while it
  holds an uncached store, so an engine behind one would deadlock (see "The
  contract as built").  Check that rule with a Murphi model before the RTL.
* The ARM keeps the targets: a CDB mailbox (Henry's `scsi_shim`
  request/sequence doorbell), staged sectors, posted status and sense.
* **Done when** a testbench matches 2a on random traffic, co-sim matches over a
  DR2 boot, and DR2, Mac OS 7.5.3 and NetBSD boot on the FPGA.

Contract for 2c (written 2026-12-19, before the RTL):

* **Blocks.**  `rtl/ncr53c94.sv` is the chip and its end of the bus;
  `rtl/dbdma_engine.sv` gains a device port; `rtl/curio_regs.sv` is the register
  path of both.  `scsi_hw` (an ARM-written bit) selects them.  With it 0 the
  bitstream is phase 1's: chip on the ARM, engine run by op 44 (`--scsi-model`).
* **One queue for both sets of registers.**  Accesses to the chip (GC + 0x10000,
  one byte) and to channel 0 (GC + 0x8000, one word) are decoded in the SoC by
  2b's rule, only while the window is drained.  Stores go into one short queue and
  take effect in order.
  * A **store** completes when it enters the queue and waits for nothing.  If the
    queue is full it is a window record instead, and the ARM passes it on.
  * A **load** is served only when the queue is empty and the last store has taken
    effect, in a fixed number of cycles.  Otherwise it is answered "retry" at once,
    as a NACKed window load is, so the L2 can take the engine's snoop.
  * The ARM's own accesses (window records, register quads) enter the same queue.
* **Deadlock rule**, checked with Murphi before the RTL: the CPU's uncached store
  never waits for the engine, and its load is retried rather than held while the
  engine may need a snoop.
* **DREQ/DACK: a byte a cycle** between the chip's FIFO and the engine's line
  buffer.  The bus runs at a byte per 100 ns (10 cycles), so neither side needs a
  rotator.  DREQ is channel status bit 5, applied when the engine is between
  commands, as the reference's callback does.
* **Data before its interrupt.**  The chip ends a command only when the engine has
  written the bytes it took and the write is visible.  The chip's interrupt is a
  wire into `gc_intc` (bit 0x0c; that block gains a `drop` input).
* **The mailbox.**  The chip keeps the bus: arbitration, selection, phase, ATN,
  ACK and the length of a message or CDB.  It asks the ARM only when the target has
  to decide:

  | Request | When | The ARM's answer |
  |---|---|---|
  | SELECT {id, atn} | the target is in the present mask | phase, count |
  | NEXT {n, atn} | the phase's bytes are used up: the CDB or message is sent, the data moved, STATUS taken, MESSAGE IN acknowledged | phase, count |
  | RESET | SCSI bus reset | none |

  `count` bytes are staged (IN buffer) before an answer with an input phase, and
  the bytes the chip sent are staged (OUT buffer) before the request.  A request
  and its answer carry a sequence number; a reset drops the one outstanding.
* **No time limit on the ARM.**  An absent target times out in the chip with no
  request at all.  A present one never times out, however slow the ARM is, so
  blocked storage cannot make a disk vanish.
* **Same targets.**  `somerset/scsi_rtl.hh` is the ARM side, one source for
  kansas_arm, the testbench and kansas_core.  It is device 7 on the existing
  `scsi_bus_t` and uses the model's own `scsi_port_t`.

What the testbench has to cover, and what is not supported:

* Select with ATN3, and Transfer Pad in every phase, DMA and not: supported, and
  in the random traffic.
* A target that disconnects mid transfer: supported where the target decides, at
  the end of a staged chunk; the ARM may stage fewer bytes than the CDB asked for
  and then go bus free.  The target cannot leave in the middle of a chunk.
* **Parity errors: not supported.**  Nothing on this bus can produce one: the bytes
  come from memory.  The 2a model never sets the status bit either; it reads 0.
* Not supported, as in 2a: target mode, reselection, synchronous transfer.

2c as built (2026-12-19; differences from the contract, and what it took):

* **The path from the window.**  The ARM puts a window store into the RTL's queue
  before it consumes the record, so no direct access can pass it.  A window load of
  a Curio register is read only once that queue is empty (`ack[24]`), and from then
  on it is not NACKed (`win_hold`): reading the interrupt status clears it, so a
  NACK after the read would lose it.  `scsi_rtl_t::next()` is this rule, shared by
  kansas_arm and kansas_core.
* **Register quads** of a device register stay the ARM's: request bit 17 says one
  is waiting, op 48 answers it.  The bench has them in its channel programs.
* **DREQ is a level** in ChannelStatus.  The model's callback shows only its edges.
* AXI: write 0x18 ctl {hw, present}, 0x19 the answer; read 0x35 the request, 0x24
  the ack (one bit up: bit 0 of that register reads 0), 0x3E a load's data.
* `--scsi-model` (kansas_arm, kansas_core) keeps the chip in C++; `--dma-model` and
  `--gc-model` imply it.  kansas_core's `--ff` runs the ISS on until the chip is idle.

Faults the bench found in the **model** (mac_53c94.cc), fixed there: a target that
left as a Transfer command began left the chip in its transfer state; Command
Complete never ended if it began with the FIFO full; Flush during a transfer did not
ask the channel for more; a command's end did not wait for what the channel could
still move; a pad of a CDB's last byte latched the phase before the target decided.

Faults it found in the **RTL**: Transfer Pad took bytes while the staging line was
still being read, so a later phase could get the old line.

**Tests.**  `tb/scsi_tb SEED STEPS`: registers, FIFO, channel, memory, interrupts,
select timeout and the targets' data against the model after each step, and guest
memory at the cycle the interrupt rises.
* 300 seeds x 12000 steps pass (500-799).  They cover mid-transfer disconnects, ATN3,
  PAD, register quads, late targets and select timeouts.  A command that would start
  on top of a running one (possible only when an interrupt was left unread) is left
  out: the chip does not define it, and the model and the RTL differ there.
* Planted bugs: 11 of 12 caught; the twelfth changes nothing a program can see.
* The model was changed for this, so its reference boots were repeated: Mac OS 7.5.3
  (CD and disk) and DR2 give the same log, CDB by CDB, and the same screen.
* `tb/soc_dir/run.sh`: random programs of chip, channel and Grand Central accesses on
  the whole SoC against the ISS: 12 seeds x 4 window settings pass.
* Co-sim (kansas_core) with SCSI through the RTL, 12M instructions a window, some with
  NACKs and snoops: DR2, Mac OS 7.5.3 and NetBSD pass.  The checker takes device loads
  from the RTL, so this shows the OS's progress and coherence, not the chip's values;
  scsi_tb checks those.  No OS window has a register quad in it.
* Mac OS takes about twice the exceptions with the chip in the SoC, for the same I/O.
  Its driver polls the status 33 times and then waits for an interrupt; a poll is 23
  cycles here and about 200 through the ARM, so the poll gives up far more often.
  No interrupt-status read came back empty in either run.
* FPGA build `kansas_scsi.bit` (not loaded yet): WNS +0.108 ns, LUTs 87.1% (was
  85.3%), no latches.

**Left for 2c:** the board: DR2, Mac OS 7.5.3 and NetBSD boots, with `--scsi-model`
as the A/B.  kansas_arm compiles and links on the host only.

Slow storage still stalls the ARM's main loop after this; disk I/O on its own
thread in kansas_arm is separate work.

### Phase 3: the other channels

**Order changed (2026-12-22): sound (channel 8) first.**  MACE is a stub on
both sides (somerset `mac_mace.hh`: transmits are dropped, receives never
come), floppy has no drive and MESH only answers its probe, so sound is the
one channel left with real traffic.  It proves a second RTL channel before the
idle ones follow.

**3a. Sound: AWACS and channel 8 in RTL (`rtl/gc_sound.sv`).**

* The sink.  Nothing on the board can play sound (the Ultra96 has no codec),
  and the board model (DingusPPC's server) took the whole queue every 10 ms
  and dropped it.  The RTL sink takes one 4-byte frame (16-bit stereo) per
  sample period at the rate AWACS's sound-control register selects, so the
  driver sees real-time completion.  `ppc_iss --snd-paced` takes rate / 100
  frames per 10 ms tick, the same rate (the bytes are the same either way).
* The capture.  The sink also writes every byte it takes to a 16 MB ring at
  DDR `0x1d000000` (not snooped: dma_snoop_shim's staging test covers
  0x1d000000 too).  AXI read 0x25 is {bytes written[31:4], rate code[2:0],
  a register quad was asked for}; `kansas_arm --snd-wav F` drains the ring to
  a .wav, as `ppc_iss --snd-wav F` does, so a board run's sound can be
  compared byte for byte with the simulator's (Mac OS 7.5.3's startup chime:
  207712 bytes at 22050 Hz).
* Registers.  AWACS (GC + 0x14000, a word every 16 bytes, 0x00 - 0x50) and
  channel 8 (GC + 0x8800 - 0x881b) are decoded with Curio's and go into
  Curio's register queue (`curio_regs.sv`), so every PL device register keeps
  one order and the proof in `formal/curio_mmio.m` still covers it.  Op bit 5
  is free in every op and marks sound: 0x20 + off a channel 8 store, 0x60 +
  off a load, 0xa0 + r an AWACS store, 0xe0 + r a load.  The window's records
  for them go to the RTL through `scsi_rtl.hh` as Curio's do.  Only whole
  words are decoded; the ISS counts any other access to them (`MAC: ...
  not one word at a register`), and Mac OS 7.5.3 makes none.
* Enable: `scsi_ctl[9]`, only with `scsi_ctl[8]` (the ARM's DBDMA command
  registers are Curio's engine's when the 53C94 is the ARM's).
  `kansas_arm --snd-model` keeps sound on the ARM.
* A register quad on channel 8 is not done (a device register LOAD/STORE_QUAD
  needs the ARM; no sound driver has been seen to use one): it sets the flag
  in 0x25 and the channel waits.
* The interrupt: Grand Central bit 8, a pulse, after the last write.
* Memory: the sound block (engine and capture) and Curio take turns in front
  of the one dma_snoop_shim.

**3a results (2026-12-22, simulation).**
* Guests: Mac OS 7.5.3, DR2 and NetBSD 11.1 on `ppc_iss` play only the ROM's
  startup chime (207712 bytes, 2.36 s at 22050 Hz, the same bytes in all
  three), and make no AWACS / channel 8 access but whole words.
* `ppc_iss --snd-paced` captures 88200 bytes per guest second; the bytes equal
  the burst server's.
* `kansas_core --mac`: the RTL's capture of the chime is byte-identical to
  `ppc_iss`'s; with `--checker 1`, 40M instructions from reset match the ISS
  (the chime running in RTL the whole time, 70480 bytes in 80.5M cycles).
* `tb/scsi_tb`: 300 seeds x 12000 steps (500-799) still pass.
* Strict XSIM: 0 errors, 0 warnings.

**3a results (2026-12-22, board, `kansas_snd.bit`, WNS +0.031, LUTs 90.95%).**
Board dir `~/ppc/kansas_snd`; boots run by `snd_boot.sh` with `--snd-wav`.
* Mac OS 7.5.3 (hd753_dma.img): reaches the Finder.  That image was not shut
  down cleanly, so the Finder shows the "not shut down properly" dialog.  The
  capture is the ROM chime, byte-identical to `ppc_iss`'s, then 50688 more
  bytes (0.57 s), presumably the dialog's alert; not checked against the ISS.
* DR2 (hd_dr2_inst.img): login panel at 99 s; capture = the chime, identical.
* NetBSD 11.1 (ans1122.rom, nva2.bin): sysinst at 459 s; capture = the chime,
  identical.
* Linux (simpleImage.somerset.elf): busybox prompt.

* N channel contexts, one mover, round-robin per access (Henry's
  `dma_engine` structure).  Order: MESH (0xa), MACE TX/RX (2/3), floppy (1),
  audio (8).  Audio is periodic and the most timing-sensitive, so it goes last.
* At this point kansas_arm no longer needs `dma_rd_ready` / `dma_wr` for
  guest memory at all.
* The MESH chip would follow 2a-2c's pattern if needed.  Today only its probe
  matters (the CD and disk are on Curio).

## Decisions for dsheffie

1. **Memory path for DMA.**
   * **Option A (recommended): Henry's.** Snoop the L2 around each DRAM
     access: PRE WBINV, POST DROP, protocol D1-D5 in somerset
     `INCLUSIVE_L2_PROTOCOL.md`, Murphi-proved, already on silicon in Henry.
   * **Option B:** route DMA through the L2 as a coherent master.  This is
     cleaner, but it means a new L2 port and new proofs.
2. **GC interrupt controller:** phase 2 as written, or pull it into phase 1
   (small, and it removes a per-tick ARM copy).
3. **Phase 1 scope:** Curio channel only (smallest, it's the one with the bug)
   or Curio + MESH together.

## Risks

* Area and timing on a design that already needs care.  The mover is one
  128-bit rotator.  The channel contexts are small; keep them in flops, or
  LUTRAM if the count grows.
* The arbiter adds latency to core misses.  Henry's weighted round robin
  favors the core; measure IPC on the Mac boot before and after.
* Byte order: DBDMA descriptors are little-endian on a big-endian guest.  Get
  the swap right once in the engine, and test it with an odd-aligned buffer
  (Henry's IRIX +8 case).
* Mid-transfer ownership: a channel moving from ARM to RTL while active.
  Switch channels only at build time; no runtime handoff.

## Defaults taken at kick-off (2026-12-18)

The three decisions above were not answered.  Work started with the recommended
option for each; any of them can still be overridden:

* Option A for the memory path (Henry's).
* The GC interrupt controller moves in phase 2 (now 2b).
* Phase 1 is the Curio channel only.

## Phase 0, step 1: the reference engine vs QEMU

`somerset/mac_dbdma.cc` is DingusPPC's DMAChannel.  It was cross-checked against
QEMU `hw/misc/macio/mac_dbdma.c` (`~/code/qemu`).  Both boot Mac OS, so a
divergence is a question, not a bug.  The RTL keeps somerset's behavior
everywhere (it boots Mac OS 8, DR2, MOSXS and NetBSD) unless a row says
otherwise, so co-sim against the ISS stays exact.

| # | Point | somerset (DingusPPC) | QEMU | RTL |
|---|---|---|---|---|
| 1 | Condition select width (wait/branch/int) | mask/value bits [7:0] over status [7:0] | bits [3:0] only | somerset.  Curio's DREQ is bit 5, so a 4-bit select could not see it.  Confirm the spec's width if a DBDMA document turns up. |
| 2 | Order at command end | wait, branch (sets BT), write-back, irq | wait, write-back, irq, branch | somerset: the written xferStatus carries this command's BT.  No driver seen reading BT. |
| 3 | xferStatus value | ch_stat \| ACTIVE, for commands < STOP | the full status register | same in practice; somerset |
| 4 | Clearing RUN while ACTIVE | evaluates the current command's interrupt condition (may raise the irq) | completes/flushes the command, then drops ACTIVE; no irq | somerset for co-sim, flagged suspect: an irq on stop is a DingusPPC artifact candidate.  Revisit in phase 2 with QEMU/MAME behavior. |
| 5 | WAKE without RUN | sets ACTIVE and runs | ignored unless RUN | somerset; flagged.  No driver path seen that wakes a stopped channel. |
| 6 | key != 0 on INPUT/OUTPUT | logged, command not run | KEY_STREAM0-3 treated as data | somerset (Curio never uses a key) |
| 7 | LOAD/STORE_QUAD to a non-RAM address | does the MMIO access (Rhapsody's MESH channel programs issue MESH commands this way) | KEY_SYSTEM only | somerset: in RTL this is an access through `arm_window`, a second requester (see the contract) |
| 8 | FLUSH on INPUT | writes back res_count / status mid-command | writes back on completion | somerset |

| 9 | WAKE while PAUSEd | sets ACTIVE and goes on with whatever transfer the stopped command left queued | no run while PAUSE | RTL starts from CommandPtr.  The one known difference from the reference; the unit test does not issue it.  No driver path seen. |

Two more cases where the reference never returns and the RTL does: a NOP or QUAD
whose wait condition holds stalls (the C++ loops), and key != 0 goes DEAD (the
C++ refetches the same command forever).

## The contract as built (phase 1, 2026-12-18)

This replaces "Phase 0, step 2" below (rings, free-running indices, direct
register decode), which stays as the record of what phase 0 tested.

**Why it changed.**  Decoding channel 0's registers in the PL takes them out of
the window's order with the 53C94's registers, which are still on the ARM: a
driver that writes the chip and then the channel could have the second seen
first.  It can also deadlock: the L2 takes no snoop while it holds an uncached
store (only loads can be NACKed), and an engine behind that store needs snoops.
With the registers in the window neither arises, and the rings, sequence epochs
and second window requester are not needed.  The cost is that a channel register
access is still an ARM round trip.  Direct decode is for phase 2c, when the 53C94
is in the PL too.

**The engine runs one command at a time** and then walks descriptors until it
blocks (stopped, stalled on a wait, or a device has to move data).  It is quiet
between commands, so its state can be read back without races.

* `cmd_data`, then `cmd = {seq[23:0], op[7:0]}`; stat0 shows `seq` when done.
* ops: 00 ChannelControl; 0c CommandPtr; 10/14/18 Interrupt/Branch/WaitSelect;
  40 device status {mask, value}; 44 the device moved N bytes; 48 the ARM did
  the register quad.
* stat0 {seq, data, newx, irq, quad_ld, quad_st, out, in}; stat1 {buffer
  offset, length}; stat2 {ChannelStatus, res_count}; stat3 CommandPtr; stat4
  address; stat5 STORE_QUAD value.
* AXI: write 0x38 cmd_data, 0x37 cmd; read 0x22, 0x23, 0x38, 0x39, 0x3C, 0x3D.
* Staging: one linear buffer per direction, IN `0x1e800000`, OUT `0x1ec00000`.
  Data sits at the guest address's low 4 bits, so the engine needs no rotator.
* A LOAD/STORE_QUAD of a device register is done by the ARM (op 48).

`somerset/dbdma_rtl.hh` (`dbdma_rtl_t`) is the ARM side: one source for
kansas_arm, the unit test and kansas_core.  It must not run while a window load
is being served, and the interrupt output is held while it is busy, so the CPU
never sees a transfer's end before its data.

`--dma-model` (kansas_arm, kansas_core) runs the channel on the C++ model
instead, for A/B on the same bitstream.

**Tests.**  `tb/dbdma_tb SEED PROGRAMS`: the engine under `dbdma_rtl.hh` against
`mac_dbdma.cc` on random descriptor programs.  60 seeds x 1500 programs pass.
`kansas_core --checker 1 --ff N`: 38 windows of 12M cycles with SCSI DMA in them
(DR2, Mac OS 7.5.3, NetBSD) pass.  No window has a register quad in it, and the
checker takes the DMA's bytes from the RTL's own stores, so it shows coherence;
the data is checked by dbdma_tb.

**FPGA (2026-12-18, kansas_dbdma.bit, uncommitted):** WNS +0.049 ns (was +0.222;
the worst path is the core's FP convert), LUTs 85.2% (was 83.3%), no latches.

* DR2 OF-stall hunt: **no stall in 40 alternating boots, 20 with the engine and
  20 with `--dma-model`**, same bitstream.  So the stall did not reproduce even
  without the engine, and the engine gets no credit for it: 0 in 20 only bounds
  each side's rate below ~14% (95%).  A clean boot has exactly 880 53C94
  interrupts before the first bus reset (as the ISS); a stall has fewer and 5-8 s
  of silence before it.  (Two earlier hunts used a detector that could not see it.)
* Time to the kernel's first bus reset: 27.93 s engine, 28.45 s `--dma-model`
  (means of 20, ranges do not overlap).
* Next bitstream, not loaded yet: with a pipe stage in the FP convert, WNS is
  +0.154 ns and LUTs 84.4%.
* DR2 reaches the login window.
* DR2 disk soak (/etc/daily every minute, kernel with a SCSI watchdog, 2026-12-19):
  **470 minutes, 498 jobs, no SCSI timeout**, with the disk image in the board's
  RAM.  With the image on the SD card it hit SCSI timeouts twice in about 3 hours:
  kansas_arm reads and writes the image in its main loop, so when the card blocks
  (writes of up to 7.9 s measured) every device stops while the guest's clock runs.
* Mac OS 7.5.3 reaches the Finder.
* NetBSD 11.1 reaches sysinst from the CD (type the boot command after ~25G
  ticks: this ROM takes ~5 minutes to its prompt on the FPGA).
* No boot used a register quad on this channel: only dbdma_tb covers them.

## Phase 0, step 2: the ARM <-> RTL channel contract (superseded)

The C++ device interface today is small:

* **channel -> device:** `xfer_from(buf, len)` and `xfer_to(buf, len)`.  The
  device moves at most `len` bytes and returns how many it actually moved
  (pull semantics).
* **device -> channel:** `set_stat(v)` (device status bits [7:0]; Curio DREQ
  is bit 5, MACE TX sets 0x20), `xfer_retry()` (a kick when data appears), and
  `dma_is_ready()` (whether the channel wants data).

The contract carries exactly that across the boundary.  It follows Henry's
invariants (`docs/arm-device-protocol.md`):

* after boot, the ARM never touches guest memory;
* the engine owns everything the guest can observe;
* data crosses only through staging rings, with free-running indices; payload,
  then entry, then index;
* doorbells carry the new index.

### Per channel

Everything is a free-running 32-bit byte count.

| Name | Owner | Meaning |
|---|---|---|
| `in_want` | PL (control block) | total bytes INPUT commands have asked for.  The ARM may deliver up to `in_want - in_prod`, which is `xfer_from`'s `len`.  A device never delivers more than the channel asked for, so its FIFO and transfer counter stay as the guest expects. |
| `in_prod` | ARM (doorbell) | total bytes the device delivered into the IN ring |
| `in_cons` | PL (control block) | total IN bytes the engine has stored to guest memory |
| `out_prod` | PL (control block) | total bytes OUTPUT commands gathered into the OUT ring |
| `out_cons` | ARM (doorbell) | total bytes the device accepted (`xfer_to`'s return) |
| `dev_stat` | ARM (doorbell) | device status bits [7:0] plus a sequence number in [31:8]; the engine applies them on a new sequence (`set_stat`) |
| `irq_count` | PL (control block) | interrupts raised; the ARM raises `gc_irq` once per increment, until the GC interrupt controller is RTL |
| `run_seq` | PL (control block) | bumped when the channel starts or stops, so the ARM proxy can drop a stale want (the RUN-clear and FLUSH residual paths) |

Completion follows the C++ semantics exactly:

* An **INPUT** command completes when `in_cons` reaches its end, i.e. the
  device delivered everything.
* An **OUTPUT** command completes only when `out_cons` passes its last byte,
  i.e. the device took it all, as `xfer_to` returning the full count does
  today.  Until then `res_count` counts down as `out_cons` moves.
* The engine never holds the memory port while it waits for the ARM.

### Device-register quads (divergence row 7)

A LOAD/STORE_QUAD whose address is not RAM becomes one `arm_window` record,
issued by the engine as a second requester.  It goes through the same ring,
ordering and NACK rules as a core MMIO access, so the ARM side needs no new
code.

### Staging layout

Device PA, so the core can never cache it (as Henry).  The control block:

| Offset | Contents |
|---|---|
| `0x1e000000` | the control block |
| `+0x60` | the window's `WIN_PROD` (exists) |
| `+0x80 + 32*ch` | per-channel PL indices: `in_want`, `in_cons`, `out_prod`, `irq_count`, `run_seq` |

The data rings:

| Offset | Size | Contents |
|---|---|---|
| `0x1e200000` | | the window's record ring (exists) |
| `0x1e800000 + 64KB*ch` | 64 KB | per-channel IN ring (device -> mem) |
| `0x1ec00000 + 64KB*ch` | 64 KB | per-channel OUT ring (mem -> device) |

The ARM-owned doorbells (`in_prod`, `out_cons`, `dev_stat`) are S00_AXI write
registers.  Their addresses are to be allocated next to the window's.

### Phase 0, step 3: the same contract in C++ first

**As built (2026-12-18).**  The ring code (`dbdma_ring.hh`, `--dbdma-split`) was
removed when the contract changed; `mac_dma_chan_t` stays.

* `dbdma_ring.hh` has `dbdma_rings_t` (the indices plus 64 KB IN/OUT rings)
  and `dbdma_port_t` (the device-side servicer, header-only so kansas_arm and
  the TB can share it).
* `mac_dma_chan_t` is the interface a device holds as its channel.
* `mac_dbdma_t` gained a ring mode (`ring_from_device` / `ring_to_device` /
  `ring_kick` / `ring_drop`).
* `ppc_iss --dbdma-split` routes the Curio channel through it.  The default
  stays the reference engine, which is what the DingusPPC lockstep needs.

**Validated (2026-12-18).**  `--dbdma-split` against the pre-refactor binary:
DR2 (15G instructions), Mac OS 7.5.3 (8G) and NetBSD (36G) give the same
console, stderr and register dump (heap pointers and the new DBDMA debug lines
masked), and the same frame where there is one (NetBSD has no display mode).
One bug found on the way: the port's IN buffer was not zeroed, so when a target
answers short (`xfer_from` still reports the full count) stack garbage reached
guest memory.  The ARM servicer must zero the tail too.

The kansas_arm timer fix (`cb_time`) is gated by `sched_from_due`, set only by
kansas_arm, for the same lockstep reason.

`mac_dbdma_t` splits along the contract into two halves:

* `dbdma_engine_t`: registers plus the descriptor walk.  It sees only guest
  memory and the rings.
* `dbdma_port_t`: what a device holds as its `channel`, with the same
  `set_stat` / `xfer_retry` / `dma_is_ready` API.  It services the rings by
  calling `dev->xfer_from` / `xfer_to`.

On the ISS both halves run in-process.  The rings are a host buffer, and the
port services the rings synchronously at the same points the current code
calls the device, so instruction timing is unchanged.

**Success criterion:** ISS SCSI_DBG logs and instruction counts are
byte-identical before and after the split on:

* the DR2 boot (700M instructions);
* the Mac OS 8 boot;
* the NetBSD/macppc boot.

On kansas_arm, `dbdma_engine_t` is then replaced channel by channel with the
RTL, and `dbdma_port_t` talks to it over AXI and staging.  This is the same
servicer source on the ISS, in the TB co-sim and on silicon, which is Henry's
lesson in verification item 2.

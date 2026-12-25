# scsiex: a bare-metal SCSI exerciser packaged as a Kansas "ROM"

## Goal
Show, without the Apple ROM, whether each SCSI path works on the ISS, the Ultra96 board and F2,
and isolate the MESH absent-target selection timeout where the Apple ROM's F2 boot diverges.
Same binary on all three; diff the console logs.

## Packaging (reuse the --mac ROM mechanism; no host changes)
- Output `scsiex.rom`: exactly 4 MB (mac_board_t::load_rom requires it), mapped at pa 0xffc00000.
- The core resets at 0xfff00100 with MSR[IP]=1, so the exception vectors are 0xfff00000 + vec
  (image offset 0x300000 + vec). The image puts the reset code at 0x300100 and a trap stub (print
  vector, SRR0, SRR1, DAR, DSISR, then halt) at every other vector.
- Code and rodata run from ROM; .data/.bss/stack in RAM at 0x00100000 up, copied/zeroed at start.
  Caches/MMU stay off (real mode, MSR[IR]=MSR[DR]=0), so device accesses are uncached.
- Toolchain: clang 18 `--target=powerpc-unknown-elf -ffreestanding -nostdlib -O2`, ld.lld with
  a linker script, llvm-objcopy -O binary, then pad to 4 MB.
- Run: `ppc_iss --mac scsiex.rom --hd IMG`, `kansas_arm --mac scsiex.rom --hd IMG`,
  `kansas_f2 --mac scsiex.rom --hd IMG`.

## Output
- Console = ESCC channel A (both ports go to stdout on every host). Polled TX, no IRQ.
- One line per step: `[t=<timebase ticks>] <phase> <detail> -> <result>`, timebase from mftb so
  lines can be compared across platforms by count and by elapsed ticks.
- End with `SCSIEX DONE pass=<n> fail=<n>`, then spin. (The run is stopped by the host, as with
  the Mac boot. Adding a sim-control halt to the --mac board can come later.)

## Tests
Grand Central base 0xf3000000. Register layouts come from the somerset models (sc53c94.cc,
mac_mesh*, mac_dbdma.cc), cross-checked against the 53C94 and MESH datasheets, not DingusPPC
alone.

1. Sanity: console, timebase rate (count TB ticks across a VIA T1 interval; this is also a
   direct readout of the host wall-clock vs core time ratio on each platform).
2. 53C94 (Curio, external bus; the disk), PIO first, then DBDMA:
   a. reset the chip and bus; read the ID/config registers.
   b. for each target 0..6: select + TEST UNIT READY; record status, or the selection timeout
      and its interrupt (both via the GC interrupt controller and the chip's status).
   c. on the disk target: INQUIRY, READ CAPACITY, READ(10) of LBA 0, 1, 64, last, plus a
      multi-block read; print a 32-bit checksum per block. The host computes the same
      checksums from the image (a small script) for the comparison.
   d. repeat (c) through DBDMA (Curio channel), checking descriptor status and interrupt.
3. MESH (internal bus, where the Apple ROM diverges on F2):
   a. reset; read its ID register.
   b. select each target 0..6 (all absent): record the selection timeout path step by step: the
      register writes, the interrupt (GC level + MESH interrupt/exception regs), and the elapsed
      TB ticks to the timeout. This is the case the ROM's SCSI Manager handles differently on F2.
   c. the same with the GC interrupt masked, polling only (separates the IRQ path from the chip).
4. Interrupt routing summary: for each source used, GC events/levels before and after the clear.

## Order of work
1. Skeleton: reset vector, trap stubs, ESCC print, mftb -> boots and prints on the ISS.
2. Test 1, then 2a-c (PIO) on the ISS, compare checksums with the image.
3. 2d, 3, 4 on the ISS.
4. The board (with mips's OK), then one F2 run (needs dsheffie's AWS approval each time).
5. Later: these drivers become OpenBIOS's ncr53c94/mesh drivers.

## Where it lives
`kansas/sw/scsiex/`. Images, the generated `expect.h` and logs stay out of the repo. It uses no
Apple code or ROM content.

## Status (2026-12-24)
All the tests are in and pass 46/46 on the ISS and the board:
- the console, timebase and VIA rate;
- the 53C94 by polled I/O (bus scan, INQUIRY, READ CAPACITY, 1/2/4/8/16-block reads checked against expect.h,
  with the 8-block read repeated 20 times);
- the 53C94 by DMA through Curio's DBDMA channel, into a buffer the CPU first dirtied through its cache, with and
  without a dcbf. On the board the inbound DMA snoop makes the sectors visible either way;
- MESH (reset, then arbitrate and select for each target; the internal bus is empty and each selection timeout is
  ~3.1M TB ticks);
- interrupt routing: the MESH and 53C94 lines raise and clear their Grand Central level and event.
The polled-I/O part found the F2 staging-vs-doorbell race (somerset win_service.h win_flush,
formal/f2_doorbell.m).

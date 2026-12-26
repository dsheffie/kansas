# Voodoo Graphics (SST-1) in the Kansas SoC: RTL plan

`ENABLE_VOODOO` (off by default) puts the hw-rasterizer SST-1 (`voodoo.sv`) in the
Kansas SoC as the card in PCI slot A1, matching the C++ model (`somerset/mac_sst1.cc`,
`ppc_iss --sst1`). **F2 only**: the frame buffer and texture memory are on chip
in UltraRAM. At the defaults (FB_AW 20 = 2 MB, TEX_AW 21 = 2 MB) that is 320
UltraRAMs: 64 for the frame buffer and 256 for texture, which is four full copies,
one per bilinear corner. That is about one of the VU47P's three SLRs, and no build has
proven its timing. TEX_AW 20 (1 MB, a size the real card shipped with) needs 192.
Check the fit against what the AWS shell reserves before choosing. The Ultra96
cannot hold any of it next to Kansas. **Scanout is read by the host**, as Control's VRAM is
today, and shown as a second display.

## What stays where

- **The ARM (board model)** keeps the PCI side: Bandit's config cycles, the card's
  config header (ID 121a:0001, class/rev 0x04000002, BAR 0 = 16 MB, command bit 1),
  and the BAR the guest assigns. As with `gc_base`/`vram_base`, the ARM writes
  `sst1_base` (BAR 0; 0 = unassigned) and forwards config writes to initEnable (0x40)
  to the RTL (`cfg_we`). A config read of 0x4c (status) is answered from the RTL.
- **The RTL** takes every core access to the 16 MB BAR window, decoded in
  `kansas_soc` the way Curio's registers are (`w_is_win` & base match & `r_drained`).
  It never reaches the window ring.

## New RTL: `rtl/sst1_card.sv` (wraps `voodoo.sv`)

1. **Bus.** A core access is a 16-byte line with a byte mask (uncached). The wrapper
   turns it into `voodoo.sv` word accesses: one per 32-bit word with any mask bit set,
   `wr_be` from the halves. **Byte lanes:** PCI is little-endian and Bandit preserves
   byte addresses (the CPU's byte at `a` is in lane `a & 3`, `mac_sst1.cc` ld/st), so
   each 32-bit word is byte-swapped between the core and the card. A store is posted
   (queued); a load is held until `rd_dv`, with a store queued ahead of it drained
   first, the same ordering as Curio (formal/curio_mmio.m).
2. **DAC read-back.** dacData (0x22c) writes go to a small ICS5342 model: PLL registers
   with defaults 0x55, 0x71, 0x79 at index 1, 7, 0xb. With initEnable bit 2 set, a read
   of fbiInit2 (0x218) returns the DAC's read data.
3. **TREX configuration sense.** With trexInit1 (0x320) bit 18 set, triangleCMD draws
   the configuration value 0x11 as a constant colour (as `mac_sst1.cc` does through
   color1).
4. **Vertical retrace.** A beam counter from the SoC clock and the video timing in the
   fbiInit registers (or a fixed 640x480@60 when unset): status bit 6 (0 = in retrace)
   and vRetrace (0x204). The driver waits for both edges.
5. **Scanout to DDR.** At each retrace a small engine reads the displayed buffer
   through `scan_x`/`scan_y` (4-cycle latency) and writes it to `SST1_DDR` with its own
   lane-0 master on the arbiter. The host reads it through the BAR like VRAM.

## Host (kansas_arm)

- Write `sst1_base` and forward config writes; answer config status from the RTL.
- `--display`: a second X window for the Voodoo picture when the card's video is on
  (fbiInit1 video enable), from `SST1_DDR`. f2-console shows the X display as is.

## Tests, in order

`voodoo.sv` itself is already checked against sst1ref by trace replay in hw-rasterizer
(ut4_fixed.vtr 23/23), so these test what is new here: the bridge, the byte swap,
the DAC, the TREX sense and the retrace.

1. **SoC:** `sw/sst1ex` `make check` sessions on the Verilated Kansas SoC with the
   card in RTL (it loads as a RAM ELF: the tb needs a RAM-ELF load path).
2. **F2:** timing at 125 MHz with `ENABLE_VOODOO`, URAM fit; then sst1ex on F2;
   then Mac OS with 3dfx's Glide/RAVE (hd_prep.img, a copy; third-party files stay
   out of the repos) and the Unreal menu through f2-console.

## Constraints

- The RTL comes from ~/code/hw-rasterizer, staged but not committed there: copy it
  into `rtl/sst1/` and record the source; do not commit the copy until David has
  approved committing hw-rasterizer.
- ~/code/kansas/somerset is in use by the hw-rasterizer session (uncommitted sst1ref,
  iss_main.cc, mac_sst1.* edits): build from a scratch kansas tree with its own
  somerset checkout, never change or rebuild that submodule.

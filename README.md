# Kansas

A Power Macintosh 8600-class SoC around the somerset PowerPC core
(`somerset/`, a submodule) for the Ultra96-v2, in the lightweight style of
the ES40: the CPU, its caches and the memory lanes are RTL; the Mac's devices
are modeled on the ARM, reached through a request/answer window
(`rtl/arm_window.sv`, `somerset/win_service.h`).  The same SoC also runs
Linux on somerset's minimal board (`sysboard.hh`).  256MB of guest RAM.

The core lives in somerset so that other machines can use it.  This repo
holds what is Kansas's own:

| path | what |
|---|---|
| `rtl/` | `kansas_soc.sv` (generated: `gen_kansas_soc.py` + `kansas_soc.tmpl` from the core's `core_l1d_l1i.sv`), `arm_window.sv`, `arm_snoop.sv` |
| `sv2v_defines` | the core's configuration for this machine (ROB, scheduler and LSU sizes, L2 shape, L1D miss engines): used by both the FPGA build and the co-sim |
| `gen_kansas_fpga.sh` | sv2v of `rtl/` + the core into `hdl/mipscore.v` (`hdl` = symlink to the Vivado IP's hdl dir, not in git) |
| `ip_hdl/` | the AXI wrapper (Kodiak's, with `kansas_soc` in `kodiak_soc`'s place) |
| `arm/` | `kansas_arm`, the ARM side (build on the board) |
| `tb/` | `kansas_core`, the whole-SoC Verilator co-sim against somerset's ISS (`top.cc -DKANSAS_SOC`), and `kansas_sample.py` (random-point RTL coverage of the Mac boot) |
| `ultra96v2_driver/` | the board driver (submodule, Kodiak's) |

## Build

```
git submodule update --init --recursive
make -C tb                 # kansas_core, in the FPGA's configuration (KNOBS= for machine.vh's defaults)
./gen_kansas_fpga.sh       # -> hdl/mipscore.v
vivado -mode batch -source ~/fpga/ultra96v2-kansas/rebuild_kansas.tcl -tclargs impl_1
```

Check the impl reports for WNS, and that the IP's `ipshared/.../mipscore.v`
matches `hdl/mipscore.v` before trusting a bitstream.

## Run (on the board)

```
make -C arm
arm/kansas_arm -f simpleImage.somerset.elf          # Linux on the minimal board (console = stdio)
arm/kansas_arm --mac pm8600.rom --hd hd753.img      # the Mac (^C stops)
```

`--mac` runs somerset's board model (`mac_board_t`, the same code as
`kansas_core --mac`) behind the window, with guest RAM, the ROM and Control's
VRAM in the FPGA's DRAM.  Device DMA is made coherent by snooping each line out
of the core's caches (`arm_snoop.sv`); a held window load is NACKed meanwhile
(the window's retry answer, re-issued by the L2).  `--cdr`, `--input` and
`--fbdump` are as in `kansas_core`.

The screen, keyboard and mouse over VNC:

```
arm/kansas_vnc.sh start             # Xtightvnc :5, VNC on port 5905
DISPLAY=:5 XAUTHORITY=/home/root/.kansasvnc.auth arm/kansas_arm --mac pm8600.rom --hd hd753.img --display :5
```

Left Alt is Command and right Alt is Option. The pointer is absolute, so
the Mac's cursor is steered to it.

## Acknowledgments

Without access to a real 8600, Kansas's devices behave like a Mac's because of
other people's years of reverse engineering and documentation:

- **DingusPPC** (The DingusPPC Development Team,
  <https://github.com/dingusdev/dingusppc>): the Mac board models Kansas runs
  against, in `powermac-sim`, are ported from it. They are the testbench
  reference for every device RTL block here.
- **MAME** (<https://github.com/mamedev/mame>): R. Belmont's Apple
  devices (DBDMA, Grand Central/Heathrow, AWACS, Cuda) and Olivier
  Galibert's NCR 53C90/53C94 and SWIM3.
- **QEMU** (<https://www.qemu.org>): the PowerMac I/O models by Fabrice
  Bellard, Jocelyn Mayer and Laurent Vivier (`mac_dbdma.c`,
  `heathrow_pic.c`). QEMU's DBDMA model in turn credits Samuel Rydh's
  Mac-on-Linux and Paul Mackerras's Linux driver.
- **Linux and NetBSD macppc**: Linux's register definitions (`dbdma.h`,
  `awacs.h`), and both kernels, which were indispensable for debugging.
- **bitsavers.org** (Al Kossow): scanned manuals and datasheets.
- **AWS's aws-fpga HDK** (<https://github.com/aws/aws-fpga>): the F2 shell,
  build flow and custom-logic template that `f2/` builds on. `f2/setup_cl.sh`
  takes the template from an aws-fpga checkout rather than copying it here.
- **Apple's own hardware documents**, preserved by the vintage Mac
  community: the *Power Macintosh 8500/7500 ERS* (Apple, July 1995),
  posted on TinkerDifferent
  (<https://tinkerdifferent.com/attachments/tnt_8500_7500_ers_19950705-pdf.29037/>),
  was read during the clean-room work. The facts in it that the RTL needs
  (the Grand Central register window, interrupt wiring and audio clock) were
  already in Kansas's interfaces, so nothing depends on it.

Per-file sources are in the file headers and `PROVENANCE.md`.

### How the RTL was kept clear of license problems

Kansas's RTL is meant to carry no GPL code, while the most complete
Power Mac models (DingusPPC) are GPL-3. We took these steps to use that work
honestly without copying it:

- **A provenance scan found and replaced GPL-derived RTL.** In December 2026
  every Mac device file was checked against DingusPPC, QEMU and MAME.
  `dbdma_engine.sv`, `gc_intc.sv` and `gc_sound.sv` had been translated from
  DingusPPC models. They were deleted and rewritten from scratch. The old
  versions remain in this repository's git history on purpose: the GPL-derived
  RTL bootstrapped and debugged the SoC against known-good models, and was
  replaced with BSD/MIT-derived RTL once the behaviour was known to work.
- **The rewrite was clean-room.** The new files were written by a fresh agent
  that had never opened DingusPPC, the old RTL or the plan documents that
  described it. It worked from:
  - permissively licensed code: QEMU's MIT `mac_dbdma.c` and
    `heathrow_pic.c`, and MAME's BSD-3 `dbdma.cpp`, `heathrow.cpp` and
    `awacs_macrisc.cpp` (MAME commit 48971e98, used with attribution); each
    license header was checked before use;
  - register facts from the Linux `dbdma.h` and `awacs.h` headers;
  - the interfaces it had to plug into: the surrounding Kansas RTL and the
    ARM-side harnesses;
  - test results from the GPL models (next point).

  `PROVENANCE.md` traces every behaviour in those files to one of these
  sources, row by row.
- **GPL models were used only as black boxes.** Where the RTL had to match
  DingusPPC-derived behaviour, the agent ran the built `powermac-sim` models
  and compared outputs (in `tb/dbdma_tb`, `tb/gc_tb`, `tb/scsi_tb` and small
  probes) without reading their source. Those behaviours are marked `TEST` in
  `PROVENANCE.md`.
- **Indirect exposure is recorded too.** A clean room run by one person
  can't be perfectly sealed, and `PROVENANCE.md` lists where it leaked:
  - the agent was given the old engine's port list, with its comments;
  - its brief and the harness comments were written by sessions that had read
    the old code;
  - it read the ARM-side harnesses (`*_rtl.hh`) in a first pass, before a
    later brief put them off limits;
  - a search result summary mentioned a DingusPPC header (not opened);
  - it read Apple's 8500/7500 ERS, though nothing in the RTL depends on it;
  - like any model, it may have seen some of this code in training.
- **Disagreements were recorded, not resolved by quietly copying one side.**
  Where MAME and the reference model behave differently, `PROVENANCE.md`
  lists the case for a human decision. Separately, the DBDMA engine was
  cross-checked against four independent models (DingusPPC-derived, QEMU,
  MAME and the clean-room RTL). They were replayed against DMA traces from
  Mac OS 8, NetBSD and Rhapsody DR2, then explored a few steps beyond each
  recorded state; the harness is `powermac-sim/difftest`.
- **Some material was deliberately not used.** Apple's leaked Mac ROM source
  circulates online and was never used. Patents were never consulted. Apple
  ROMs and third-party software are not in this repository.

## License

Kansas's own code is under the BSD 3-Clause license (`LICENSE`). Some files
also carry other notices:

- `rtl/dbdma_engine.sv`, `rtl/gc_intc.sv`, `rtl/gc_sound.sv` and
  `rtl/ncr53c94.sv` follow MAME code used under its BSD-3-Clause license;
  each file carries MAME's notice.
- The `powermac-sim` submodule is GPL-3.0-or-later. Programs that link it
  (`kansas_arm`, `kansas_f2`, `kansas_core` and the `tb/*_tb` testbenches)
  are GPL combined works. The RTL is not derived from it.
- `f2/` builds against AWS's aws-fpga HDK, whose files keep their own
  licenses and stay in the aws-fpga tree.

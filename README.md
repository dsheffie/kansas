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

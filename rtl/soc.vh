`ifndef __soc_hdr__
`define __soc_hdr__

/* soc.vh: the Kansas SoC's configuration.  somerset's machine.vh holds the core's
 * knobs; this file holds the board's, and sets the core knobs whose value the board
 * decides, before machine.vh fills in its defaults.  So it must be read FIRST: every
 * kansas RTL file includes it (it includes machine.vh), and a build that lists the
 * core's files ahead of the SoC's (sv2v, gen_kansas_fpga.sh, f2/setup_cl.sh) names
 * this file first. */
`ifdef __machine_hdr__
 `SOC_VH_MUST_BE_READ_BEFORE_MACHINE_VH /* undefined: stops the build */
`endif

/* KANSAS_CLK_MHZ: the SoC clock (the F2 wrapper's MMCM, f2/setup_cl.sh).  The
 * timebase stays 12.5 MHz, the 8600's (its 50 MHz bus / 4), so it must be a
 * multiple of 12.5; the clock-derived device constants (ncr53c94.sv, gc_sound.sv)
 * follow it too. */
`ifndef KANSAS_CLK_MHZ
 `define KANSAS_CLK_MHZ 100
`endif

/* The Mac's hard-reset MSR (IP: vectors at 0xfff00000) and DEC (all ones, as
 * DingusPPC), and a timebase clocked by the cycle counter (TB_CYCLES), once per
 * TB_DIV cycles.  The co-sim checker takes TB, DEC and the decrementer interrupt
 * from the RTL (top.cc). */
`define PPC_RESET_MSR (32'd1 << 6)
`define PPC_RESET_DEC 32'hffffffff
`define TB_CYCLES
`define TB_DIV ((`KANSAS_CLK_MHZ * 2) / 25)

`include "machine.vh"

`endif

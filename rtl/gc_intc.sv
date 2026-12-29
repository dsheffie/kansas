// -----------------------------------------------------------------------------
// gc_intc.sv -- Grand Central's interrupt controller: the events, mask, clear
// and levels registers (GC + 0x20 .. 0x2c, little-endian words) and the CPU's
// interrupt.
//
// Written from the register layout the SoC decodes (kansas_soc.sv, gc_rtl.hh)
// and QEMU's MIT-licensed hw/intc/heathrow_pic.c (Fabrice Bellard, Jocelyn
// Mayer; the similar Heathrow
// controller: an event latched on a level's rising edge, the interrupt being
// events & mask); behavior cross-referenced with powermac-sim's Mac board model by
// black-box tests (PROVENANCE.md: the probes and tb/gc_tb).
//
// Parts of the behaviour follow MAME, used under its BSD-3-Clause license
// (mamedev/mame commit 48971e985f2864b47188130b35f3363df959f678):
//   src/mame/apple/heathrow.cpp (macio_device): in the mask-bit-31 mode every
//   level change latches an event, a clear of bit 31 clears all events, and a
//   clear of a DMA source drops its level and relatches a level still high.
//   license:BSD-3-Clause
//   copyright-holders:R. Belmont
//
//   Redistribution and use in source and binary forms, with or without
//   modification, are permitted provided that the following conditions are
//   met:
//   1. Redistributions of source code must retain the above copyright
//      notice, this list of conditions and the following disclaimer.
//   2. Redistributions in binary form must reproduce the above copyright
//      notice, this list of conditions and the following disclaimer in the
//      documentation and/or other materials provided with the distribution.
//   3. Neither the name of the copyright holder nor the names of its
//      contributors may be used to endorse or promote products derived from
//      this software without specific prior written permission.
//   THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS
//   IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED
//   TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A
//   PARTICULAR PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL THE COPYRIGHT
//   HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
//   SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED
//   TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
//   PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF
//   LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING
//   NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
//   SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
//
//   a level's rising edge latches its event.  With mask bit 31 set (the
//   "68k-style" mode) a falling edge latches it too.
//   sources 0-10 (the DMA channels) are pulses: a clear of one also drops its
//   level.
//   a clear of bit 31 clears every event in that mode (and nothing else), and
//   is ignored otherwise.  The interrupt is (events & mask) != 0.
//   reads: events & mask, mask, 0, levels (bit 11 reads as 1).
//
// In one cycle the ARM's operation comes first, then the RTL devices' raise
// and drop, then the CPU's store; a load sees the state before the cycle.
// The ARM: cmd = {seq[23:0], op}, data in cmd_data: 0 raise, 1 drop (data =
// the bits), 2 a mask store, 3 a clear store, 4 set the events (handoff).
// -----------------------------------------------------------------------------
module gc_intc
  (input  logic         clk,
   input  logic         reset,
   /* the ARM */
   input  logic [31:0]  cmd_data,
   input  logic [31:0]  cmd,
   output logic [31:0]  events,
   output logic [31:0]  mask,
   output logic [31:0]  levels,
   /* the RTL devices: one-cycle pulses */
   input  logic [31:0]  raise,
   input  logic [31:0]  drop,
   /* the CPU: a word access, done two cycles after sel */
   input  logic         sel,
   input  logic         store,
   input  logic [1:0]   regno,          // 0 events & mask, 1 mask, 2 clear, 3 levels
   input  logic [31:0]  wdata,
   output logic         done,
   output logic [31:0]  rdata,
   /* the CPU's interrupt */
   output logic         irq);

   localparam logic [31:0] PULSE = 32'h000007ff;   /* sources 0-10 */
   localparam logic [31:0] LV_ONE = 32'h00000800;  /* bit 11 reads as 1 (TEST) */
   localparam logic [7:0] OP_RAISE = 8'd0, OP_DROP = 8'd1, OP_MASK = 8'd2, OP_CLEAR = 8'd3, OP_EVENTS = 8'd4;

   logic [31:0] r_ev, n_ev;
   logic [31:0] r_mask, n_mask;
   logic [31:0] r_lv, n_lv;
   logic [23:0] r_seq, n_seq;
   logic        r_sel, n_sel;          /* the CPU's access, a cycle later */
   logic        r_st, n_st;
   logic [1:0]  r_regno, n_regno;
   logic [31:0] r_wdata, n_wdata;
   logic        r_done, n_done;
   logic [31:0] r_rdata, n_rdata;
   logic [31:0] t_c, t_up, t_dn;

   assign events = r_ev;
   assign mask = r_mask;
   assign levels = r_lv;
   assign done = r_done;
   assign rdata = r_rdata;
   assign irq = |(r_ev & r_mask);

   wire w_cmd = (cmd[31:8] != r_seq);

   always_comb
     begin
	n_ev = r_ev;
	n_mask = r_mask;
	n_lv = r_lv;
	n_seq = r_seq;
	n_sel = sel;
	n_st = store;
	n_regno = regno;
	n_wdata = wdata;
	n_done = r_sel;
	n_rdata = r_rdata;
	t_c = 32'd0;
	t_up = 32'd0;
	t_dn = 32'd0;

	/* a load: the state before this cycle */
	if(r_sel & !r_st)
	  begin
	     n_rdata = (r_regno == 2'd0) ? (r_ev & r_mask) : (r_regno == 2'd1) ? r_mask :
		       (r_regno == 2'd2) ? 32'd0 : (r_lv | LV_ONE);
	  end

	/* 1: the ARM's operation */
	if(w_cmd)
	  begin
	     n_seq = cmd[31:8];
	     case(cmd[7:0])
	       OP_RAISE:
		 begin
		    t_up = cmd_data;
		 end
	       OP_DROP:
		 begin
		    t_dn = cmd_data;
		 end
	       OP_MASK:
		 begin
		    n_mask = cmd_data;
		 end
	       OP_CLEAR:
		 begin
		    t_c = cmd_data;
		 end
	       OP_EVENTS:
		 begin
		    n_ev = cmd_data;
		 end
	       default:
		 begin
		 end
	     endcase // case (cmd[7:0])
	  end
	/* (a clear: bit 31 clears all in the 68k-style mode and is ignored
	 * otherwise; a pulse source's level drops with its event) */
	t_dn = t_dn | ((n_mask[31] & t_c[31]) ? 32'd0 : (t_c & PULSE));
	t_c = n_mask[31] ? (t_c[31] ? 32'hffffffff : t_c) : {1'b0, t_c[30:0]};
	n_ev = n_ev & ~t_c;
	n_ev = n_ev | (t_up & ~n_lv) | (n_mask[31] ? (t_dn & n_lv) : 32'd0);
	n_lv = (n_lv | t_up) & ~t_dn;

	/* 2: the RTL devices */
	n_ev = n_ev | (raise & ~n_lv) | (n_mask[31] ? (drop & n_lv) : 32'd0);
	n_lv = (n_lv | raise) & ~drop;

	/* 3: the CPU's store */
	t_c = 32'd0;
	t_dn = 32'd0;
	if(r_sel & r_st & (r_regno == 2'd1))
	  begin
	     n_mask = r_wdata;
	  end
	if(r_sel & r_st & (r_regno == 2'd2))
	  begin
	     t_c = n_mask[31] ? (r_wdata[31] ? 32'hffffffff : r_wdata) : {1'b0, r_wdata[30:0]};
	  end
	n_ev = n_ev & ~t_c;
	t_dn = (t_c == 32'hffffffff) ? 32'd0 : (t_c & PULSE);
	n_ev = n_ev | (n_mask[31] ? (t_dn & n_lv) : 32'd0);
	n_lv = n_lv & ~t_dn;
     end // always_comb

   always_ff @(posedge clk)
     begin
	if(reset)
	  begin
	     r_ev <= 32'd0;
	     r_mask <= 32'd0;
	     r_lv <= 32'd0;
	     r_seq <= 24'd0;
	     r_sel <= 1'b0;
	     r_st <= 1'b0;
	     r_regno <= 2'd0;
	     r_wdata <= 32'd0;
	     r_done <= 1'b0;
	     r_rdata <= 32'd0;
	  end
	else
	  begin
	     r_ev <= n_ev;
	     r_mask <= n_mask;
	     r_lv <= n_lv;
	     r_seq <= n_seq;
	     r_sel <= n_sel;
	     r_st <= n_st;
	     r_regno <= n_regno;
	     r_wdata <= n_wdata;
	     r_done <= n_done;
	     r_rdata <= n_rdata;
	  end
     end // always_ff

endmodule // gc_intc

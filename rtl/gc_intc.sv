// -----------------------------------------------------------------------------
// gc_intc.sv -- Grand Central's interrupt controller: events, mask and levels
// (the registers at GC + 0x20 .. 0x2c).  The semantics are somerset's
// mac_board.cc (gc_irq, gc_st), DingusPPC's: a source's 0 -> 1 edge latches its
// event, and its 1 -> 0 edge too in the 68k-style mode (mask[31]); events hold
// until cleared; the CPU's pin is |(events & mask).
//
// Three things change it, in this order when they come in the same cycle:
//   the ARM (gc_rtl.hh): cmd = {seq, op}, done once when seq changes
//      0 raise / 1 drop the level bits in cmd_data     2 mask = cmd_data
//      3 the clear register = cmd_data                 4 events = cmd_data
//   the RTL devices: raise and drop, a pulse per bit (as ops 0 and 1)
//   the CPU: sel, for a register kansas_soc decodes here (DBDMA_RTL_PLAN.md 2b:
//      only while the ARM has served every window record, so the order with the
//      accesses the ARM serves is the CPU's)
// done and rdata come two cycles after sel, when the state has the access: a
// clear's effect on irq is visible before the store completes.
//
// The registers are little-endian, so a lane of the bus (byte i of the line in
// bits [8i+7:8i]) is the register's value with no swap.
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
   /* the RTL devices */
   input  logic [31:0]  raise,
   input  logic [31:0]  drop,
   /* the CPU: one 4-byte register */
   input  logic         sel,
   input  logic         store,
   input  logic [1:0]   regno,          // 0 events & mask, 1 mask, 2 clear, 3 levels
   input  logic [31:0]  wdata,
   output logic         done,
   output logic [31:0]  rdata,
   /* the CPU's interrupt pin */
   output logic         irq);

   localparam logic [7:0] OP_RAISE  = 8'd0;
   localparam logic [7:0] OP_DROP   = 8'd1;
   localparam logic [7:0] OP_MASK   = 8'd2;
   localparam logic [7:0] OP_CLEAR  = 8'd3;
   localparam logic [7:0] OP_EVENTS = 8'd4;

   logic [31:0] r_events, n_events;
   logic [31:0] r_mask, n_mask;
   logic [31:0] r_levels, n_levels;
   logic [23:0] r_seq, n_seq;
   logic        r_sel;
   logic        r_store;
   logic [1:0]  r_regno;
   logic [31:0] r_wdata;
   logic        r_done;
   logic [31:0] r_rdata, n_rdata;

   logic [31:0] t_dma;                  /* a clear's DMA channel levels */
   logic        t_clr;
   logic [31:0] t_clr_val;

   wire w_cmd = (cmd[31:8] != r_seq);
   wire w_cpu_mask = r_sel & r_store & (r_regno == 2'd1);
   wire w_cpu_clr = r_sel & r_store & (r_regno == 2'd2);

   always_comb
     begin
	n_events = r_events;
	n_mask = r_mask;
	n_levels = r_levels;
	n_seq = cmd[31:8];
	if(w_cmd)
	  begin
	     case(cmd[7:0])
	       OP_RAISE:
		 begin
		    n_events = r_events | (cmd_data & ~r_levels);
		    n_levels = r_levels | cmd_data;
		 end
	       OP_DROP:
		 begin
		    n_events = r_events | (r_mask[31] ? (cmd_data & r_levels) : 32'd0);
		    n_levels = r_levels & ~cmd_data;
		 end
	       OP_MASK:
		 begin
		    n_mask = cmd_data;
		 end
	       OP_EVENTS:
		 begin
		    n_events = cmd_data;
		 end
	       default:
		 begin
		    /* OP_CLEAR: below, with the CPU's */
		 end
	     endcase // case (cmd[7:0])
	  end
	/* the CPU's clear waits for every record, so never meets the ARM's */
	t_clr = w_cpu_clr | (w_cmd & (cmd[7:0] == OP_CLEAR));
	t_clr_val = w_cpu_clr ? r_wdata : cmd_data;
	n_events = n_events | (raise & ~n_levels) | (n_mask[31] ? (drop & n_levels) : 32'd0);
	n_levels = (n_levels | raise) & ~drop;
	t_dma = {21'd0, t_clr_val[10:0]};
	if(t_clr)
	  begin
	     if(n_mask[31] & t_clr_val[31])
	       begin
		  n_events = 32'd0;
	       end
	     else
	       begin
		  /* a level this clears is an event in the 68k-style mode */
		  n_events = (n_events & ~{1'b0, t_clr_val[30:0]}) |
			     (n_mask[31] ? (n_levels & t_dma) : 32'd0);
		  n_levels = n_levels & ~t_dma;
	       end
	  end
	if(w_cpu_mask)
	  begin
	     n_mask = r_wdata;
	  end
	n_rdata = (r_regno == 2'd0) ? (r_events & r_mask) :
		  (r_regno == 2'd1) ? r_mask :
		  (r_regno == 2'd2) ? 32'd0 :
		  (r_levels | 32'h0000_0800);
     end // always_comb

   always_ff @(posedge clk)
     begin
	if(reset)
	  begin
	     r_events <= 32'd0;
	     r_mask <= 32'd0;
	     r_levels <= 32'd0;
	     r_seq <= 24'd0;
	     r_sel <= 1'b0;
	     r_store <= 1'b0;
	     r_regno <= 2'd0;
	     r_wdata <= 32'd0;
	     r_done <= 1'b0;
	     r_rdata <= 32'd0;
	  end
	else
	  begin
	     r_events <= n_events;
	     r_mask <= n_mask;
	     r_levels <= n_levels;
	     r_seq <= n_seq;
	     r_sel <= sel;
	     r_store <= store;
	     r_regno <= regno;
	     r_wdata <= wdata;
	     r_done <= r_sel;
	     r_rdata <= n_rdata;
	  end
     end // always_ff

   assign events = r_events;
   assign mask = r_mask;
   assign levels = r_levels;
   assign done = r_done;
   assign rdata = r_rdata;
   assign irq = |(r_events & r_mask);

endmodule // gc_intc

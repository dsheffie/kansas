// -----------------------------------------------------------------------------
// curio_regs.sv -- the register path of the RTL 53C94 and its DBDMA channel:
// one queue for both, so their stores take effect in the order they were made
// (DBDMA_RTL_PLAN.md, "Contract for 2c"; formal/curio_mmio.m is its proof).
//
//   the CPU (kansas_soc, only while the window is drained):
//      a store is done when it is queued; room says there is a slot, else the
//      SoC sends it to the window
//      a load is served when every store before it has taken effect; otherwise
//      it ends at once with retry, so the L2 can take the engine's snoop
//   the ARM (scsi_rtl.hh), for what came through the window:
//      cmd = {seq[23:0], op}, data in cmd_data:  00-18 a channel register
//      store;  40 + r a channel register load;  80 + r a chip store;  c0 + r a
//      chip load.  Bit 5 set: sound's (gc_sound.sv): its channel (8) for the
//      channel ops, AWACS (r = its register 0-5) for the chip ops
//      ack = {empty, seq}, its seq when it, and all before it, took effect;
//      empty: nothing is queued, the CPU's stores included.  ack_data: the load's
//      (op 48, a register quad done, is the engine's own: not here)
// -----------------------------------------------------------------------------
module curio_regs
  (input  logic         clk,
   input  logic         reset,
   input  logic         hw,
   /* the CPU */
   output logic         room,
   input  logic         sel,
   input  logic         store,
   input  logic         chip,           // 1 the 53C94, 0 the channel
   input  logic         snd,            // AWACS / channel 8 instead
   input  logic [4:0]   regno,          // the chip's register, or the channel's offset
   input  logic [31:0]  wdata,
   output logic         done,
   output logic         retry,
   output logic [31:0]  rdata,
   /* the ARM */
   input  logic [31:0]  cmd_data,
   input  logic [31:0]  cmd,
   output logic [31:0]  ack,
   output logic [31:0]  ack_data,
   /* the chip */
   input  logic         acc_ready,
   output logic         acc_valid,
   output logic         acc_store,
   output logic [3:0]   acc_reg,
   output logic [7:0]   acc_wdata,
   input  logic [7:0]   acc_rdata,
   /* the channel (dbdma_engine.sv) */
   output logic         reg_valid,
   output logic [7:0]   reg_op,
   output logic [31:0]  reg_data,
   input  logic         reg_done,
   input  logic [15:0]  ch_stat,
   input  logic [31:0]  ch_ptr,
   /* sound (gc_sound.sv): AWACS, done in the cycle, and channel 8 */
   output logic         aw_valid,
   output logic         aw_store,
   output logic [2:0]   aw_reg,
   output logic [31:0]  aw_wdata,
   input  logic [31:0]  aw_rdata,
   output logic         reg8_valid,
   input  logic         reg8_done,
   input  logic [15:0]  ch8_stat,
   input  logic [31:0]  ch8_ptr);

   localparam int LG_N = 3;
   localparam int N = 1 << LG_N;

   typedef struct packed {
      logic        arm;                 /* the ARM waits for it */
      logic [7:0]  op;                  /* as the ARM's */
      logic [31:0] data;
   } ent_t;

   ent_t          r_q[N-1:0];
   logic [LG_N:0] r_head, n_head;
   logic [LG_N:0] r_tail, n_tail;
   logic [23:0]   r_seq, n_seq;          /* the ARM's last op taken */
   logic [23:0]   r_ack, n_ack;
   logic [31:0]   r_ackd, n_ackd;
   logic          r_arm_rd, n_arm_rd;    /* a chip load's byte is in acc_rdata */
   logic          r_ld, n_ld;            /* the same, for the CPU */
   logic          r_done, n_done;
   logic          r_retry, n_retry;
   logic [31:0]   r_rdata, n_rdata;
   logic [31:0]   r_isel, n_isel;        /* the channel's selects, to read back */
   logic [31:0]   r_bsel, n_bsel;
   logic [31:0]   r_wsel, n_wsel;
   logic [31:0]   r_isel8, n_isel8;      /* channel 8's */
   logic [31:0]   r_bsel8, n_bsel8;
   logic [31:0]   r_wsel8, n_wsel8;
   logic          t_push;
   ent_t          t_new;

   wire w_empty = (r_head == r_tail);
   wire w_full = (r_head[LG_N-1:0] == r_tail[LG_N-1:0]) & !w_empty;
   ent_t w_h;
   assign w_h = r_q[r_head[LG_N-1:0]];
   wire w_cmd = hw & (cmd[31:8] != r_seq) & (cmd[7:0] != 8'h48);

   /* the head of the queue; op bit 5 is sound's */
   wire w_h_snd = w_h.op[5];
   wire w_go_chip = !w_empty & w_h.op[7] & !w_h_snd & acc_ready & !r_arm_rd;
   wire w_go_aw = !w_empty & w_h.op[7] & w_h_snd & !r_arm_rd;
   wire w_go_ch = !w_empty & (w_h.op[7:6] == 2'd0);
   wire w_go_chld = !w_empty & (w_h.op[7:6] == 2'd1) & !r_arm_rd;
   wire w_pop = w_go_chip | w_go_aw | (w_go_ch & (w_h_snd ? reg8_done : reg_done)) | w_go_chld;
   /* the CPU's load of the chip, with the queue empty */
   wire w_ld_chip = sel & !store & chip & !snd & w_empty & acc_ready & !r_arm_rd;
   /* ... and of AWACS: answered at once */
   wire w_ld_aw = sel & !store & chip & snd & w_empty & !r_arm_rd;

   assign room = hw & !w_full & !w_cmd;
   assign acc_valid = w_go_chip | w_ld_chip;
   assign acc_store = w_go_chip & !w_h.op[6];
   assign acc_reg = w_go_chip ? w_h.op[3:0] : regno[3:0];
   assign acc_wdata = w_h.data[7:0];
   assign reg_valid = w_go_ch & !w_h_snd;
   assign reg8_valid = w_go_ch & w_h_snd;
   assign reg_op = {w_h.op[7:6], 1'b0, w_h.op[4:0]};
   assign aw_valid = w_go_aw | w_ld_aw;
   assign aw_store = w_go_aw & !w_h.op[6];
   assign aw_reg = w_go_aw ? w_h.op[2:0] : regno[2:0];
   assign aw_wdata = w_h.data;
   assign reg_data = w_h.data;
   assign done = r_done;
   assign retry = r_retry;
   assign rdata = r_rdata;
   assign ack = {7'd0, w_empty & !w_cmd & !r_arm_rd, r_ack};
   assign ack_data = r_ackd;
   /* a channel register's value, for the CPU or the ARM */
   wire [4:0] w_choff = w_go_chld ? w_h.op[4:0] : regno;
   wire w_ch8 = w_go_chld ? w_h_snd : snd;
   wire [31:0] w_chv = (w_choff == 5'h04) ? {16'd0, (w_ch8 ? ch8_stat : ch_stat)} :
	       (w_choff == 5'h0c) ? (w_ch8 ? ch8_ptr : ch_ptr) :
	       (w_choff == 5'h10) ? (w_ch8 ? r_isel8 : r_isel) :
	       (w_choff == 5'h14) ? (w_ch8 ? r_bsel8 : r_bsel) :
	       (w_choff == 5'h18) ? (w_ch8 ? r_wsel8 : r_wsel) : 32'd0;

   always_comb
     begin
	n_head = r_head + {{LG_N{1'b0}}, w_pop};
	n_seq = r_seq;
	n_ack = r_ack;
	n_ackd = r_ackd;
	n_arm_rd = 1'b0;
	n_ld = 1'b0;
	n_done = 1'b0;
	n_retry = 1'b0;
	n_rdata = r_rdata;
	n_isel = r_isel;
	n_bsel = r_bsel;
	n_wsel = r_wsel;
	n_isel8 = r_isel8;
	n_bsel8 = r_bsel8;
	n_wsel8 = r_wsel8;
	t_push = 1'b0;
	t_new.arm = 1'b0;
	t_new.op = {chip, 1'b0, snd, regno};
	t_new.data = wdata;

	/* the CPU; the SoC raises sel for a store only with room */
	if(sel & store)
	  begin
	     t_push = 1'b1;
	     n_done = 1'b1;
	  end
	else if(w_ld_chip)
	  begin
	     n_ld = 1'b1;
	  end
	else if(w_ld_aw)
	  begin
	     n_done = 1'b1;
	     n_rdata = aw_rdata;
	  end
	else if(sel)
	  begin
	     n_done = 1'b1;
	     n_retry = chip | !w_empty;
	     n_rdata = w_chv;
	  end
	if(r_ld)
	  begin
	     n_done = 1'b1;
	     n_rdata = {24'd0, acc_rdata};
	  end

	/* the ARM: behind the window's record, so never with the CPU's */
	if(w_cmd & !w_full & !(sel & store))
	  begin
	     t_push = 1'b1;
	     t_new.arm = 1'b1;
	     t_new.op = cmd[7:0];
	     t_new.data = cmd_data;
	     n_seq = cmd[31:8];
	  end

	/* the head's effect */
	if(w_pop)
	  begin
	     if(w_h.arm)
	       begin
		  if(w_go_chip & w_h.op[6])
		    begin
		       n_arm_rd = 1'b1;
		    end
		  else
		    begin
		       n_ack = r_seq;
		       n_ackd = w_go_aw ? aw_rdata : w_chv;
		    end
	       end
	     if(w_go_ch & !w_h_snd)
	       begin
		  n_isel = (w_h.op == 8'h10) ? (w_h.data & 32'h00ff00ff) : r_isel;
		  n_bsel = (w_h.op == 8'h14) ? (w_h.data & 32'h00ff00ff) : r_bsel;
		  n_wsel = (w_h.op == 8'h18) ? (w_h.data & 32'h00ff00ff) : r_wsel;
	       end
	     if(w_go_ch & w_h_snd)
	       begin
		  n_isel8 = (w_h.op == 8'h30) ? (w_h.data & 32'h00ff00ff) : r_isel8;
		  n_bsel8 = (w_h.op == 8'h34) ? (w_h.data & 32'h00ff00ff) : r_bsel8;
		  n_wsel8 = (w_h.op == 8'h38) ? (w_h.data & 32'h00ff00ff) : r_wsel8;
	       end
	  end
	if(r_arm_rd)
	  begin
	     n_ack = r_seq;
	     n_ackd = {24'd0, acc_rdata};
	  end
	n_tail = r_tail + {{LG_N{1'b0}}, t_push};
	/* not in use: an op of the engine's own, before, is not ours later */
	if(!hw)
	  begin
	     n_seq = cmd[31:8];
	     n_ack = cmd[31:8];
	  end
     end // always_comb

   always_ff @(posedge clk)
     begin
	if(t_push)
	  begin
	     r_q[r_tail[LG_N-1:0]] <= t_new;
	  end
     end // always_ff

   always_ff @(posedge clk)
     begin
	if(reset)
	  begin
	     r_head <= 'd0;
	     r_tail <= 'd0;
	     r_seq <= 24'd0;
	     r_ack <= 24'd0;
	     r_ackd <= 32'd0;
	     r_arm_rd <= 1'b0;
	     r_ld <= 1'b0;
	     r_done <= 1'b0;
	     r_retry <= 1'b0;
	     r_rdata <= 32'd0;
	     r_isel <= 32'd0;
	     r_bsel <= 32'd0;
	     r_wsel <= 32'd0;
	     r_isel8 <= 32'd0;
	     r_bsel8 <= 32'd0;
	     r_wsel8 <= 32'd0;
	  end
	else
	  begin
	     r_head <= n_head;
	     r_tail <= n_tail;
	     r_seq <= n_seq;
	     r_ack <= n_ack;
	     r_ackd <= n_ackd;
	     r_arm_rd <= n_arm_rd;
	     r_ld <= n_ld;
	     r_done <= n_done;
	     r_retry <= n_retry;
	     r_rdata <= n_rdata;
	     r_isel <= n_isel;
	     r_bsel <= n_bsel;
	     r_wsel <= n_wsel;
	     r_isel8 <= n_isel8;
	     r_bsel8 <= n_bsel8;
	     r_wsel8 <= n_wsel8;
	  end
     end // always_ff

endmodule // curio_regs

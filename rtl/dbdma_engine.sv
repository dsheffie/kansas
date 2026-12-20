`include "machine.vh"
// -----------------------------------------------------------------------------
// dbdma_engine.sv -- one Grand Central DBDMA channel (Curio's, channel 0): the
// channel registers, the descriptor walk and the data mover.  The semantics are
// somerset's mac_dbdma.cc (DBDMA_RTL_PLAN.md phase 0 lists where that differs
// from QEMU).
//
// The ARM runs it as a coprocessor (somerset dbdma_rtl.hh): it writes cmd_data,
// then cmd = {seq, op} with a new seq.  The engine does the operation and walks
// descriptors until it blocks -- on the device, a wait condition, or a stopped
// channel -- and then stat0's seq is the command's.  It does nothing on its own
// between commands, so what it reports stays true until the next one.
//
//   op 00       ChannelControl {mask, value}     0c  CommandPtr
//      10/14/18 Interrupt/Branch/WaitSelect      40  status bits {mask, value}
//      44       the device moved cmd_data bytes of the current command (0: retry)
//      48       the ARM did the register quad; cmd_data = a LOAD_QUAD's value
//
//   stat0 {seq[23:0], 1'd0, data, newx, irq, quad_ld, quad_st, out, in}
//           in/out: the command wants / offers the device len bytes;  quad_*:
//           a LOAD/STORE_QUAD of a device register, for the ARM to do;
//           irq / newx: an interrupt condition met / a data command begun
//           during this command;  data: the current command is a data command
//   stat1 {8'd0, 4'd0, addr[3:0], len[15:0]}     stat2 {ch_stat, res_count}
//   stat3 CommandPtr     stat4 address     stat5 the STORE_QUAD's value
//
// Data crosses in staging memory, one command at a time, the byte for guest
// address a at buffer offset (a - (start & ~15)): lines copy to lines, so there
// is no byte rotate.  INPUT: the ARM fills IN_PA and op 44 moves the bytes to
// guest memory.  OUTPUT: the engine copies the buffer to OUT_PA when the command
// starts.  All memory goes through dma_snoop_shim, so a command is done only
// when its last write is visible to the CPU.
//
// With dev_hw the device is RTL (ncr53c94.sv, DBDMA_RTL_PLAN.md 2c).  The
// register writes come from reg_* (the same ops; done when the write has taken
// effect) and the bytes from the device port, one a cycle, so op 44 and the
// staging buffers are not used; of the ARM's ops only 48 is left.  The
// device's DREQ is status bit 5, taken between commands.  in_want / out_want:
// the channel would move bytes;  quiet: nothing more happens here until
// something outside changes, and every byte taken has reached memory.
// -----------------------------------------------------------------------------
module dbdma_engine #(parameter logic [31:0] IN_PA   = 32'h1e800000,
		      parameter logic [31:0] OUT_PA  = 32'h1ec00000,
		      parameter logic [31:0] ROM_DDR = 32'h10000000)
  (input  logic                 clk,
   input  logic                 reset,
   /* the ARM */
   input  logic [31:0]          cmd_data,
   input  logic [31:0]          cmd,
   output logic [31:0]          stat0,
   output logic [31:0]          stat1,
   output logic [31:0]          stat2,
   output logic [31:0]          stat3,
   output logic [31:0]          stat4,
   output logic [31:0]          stat5,
   output logic                 irq,        // an interrupt condition is met: a pulse
   /* the RTL device's side (dev_hw) */
   input  logic                 dev_hw,
   input  logic                 reg_valid,  // a register write, held until reg_done
   input  logic [7:0]           reg_op,
   input  logic [31:0]          reg_data,
   output logic                 reg_done,
   input  logic                 dev_drq,
   input  logic                 in_valid,   // a byte from the device
   input  logic [7:0]           in_byte,
   output logic                 in_ready,
   input  logic                 out_ready,  // a byte to the device
   output logic                 out_valid,
   output logic [7:0]           out_byte,
   output logic                 in_want,
   output logic                 out_want,
   output logic                 quiet,
   /* memory (dma_snoop_shim's upstream port): held until mem_rsp_valid */
   output logic                 mem_req_valid,
   output logic [`PA_WIDTH-1:0] mem_req_addr,
   output logic [4:0]           mem_req_opcode,
   output logic [127:0]         mem_req_store_data,
   output logic [15:0]          mem_req_mask,
   input  logic                 mem_rsp_valid,
   input  logic [127:0]         mem_rsp_load_data);

   localparam logic [7:0] OP_CTL    = 8'h00;
   localparam logic [7:0] OP_PTR    = 8'h0c;
   localparam logic [7:0] OP_INTSEL = 8'h10;
   localparam logic [7:0] OP_BRSEL  = 8'h14;
   localparam logic [7:0] OP_WTSEL  = 8'h18;
   localparam logic [7:0] OP_STAT   = 8'h40;
   localparam logic [7:0] OP_MOVED  = 8'h44;
   localparam logic [7:0] OP_QUAD   = 8'h48;

   /* ChannelStatus */
   localparam int BT = 8, ACTIVE = 10, DEAD = 11, WAKE = 12, FLUSH = 13, PAUSE = 14, RUN = 15;

   localparam logic [3:0] CMD_INPUT_MORE = 4'd2, CMD_INPUT_LAST = 4'd3, CMD_STORE_QUAD = 4'd4,
			  CMD_LOAD_QUAD = 4'd5, CMD_NOP = 4'd6, CMD_STOP = 4'd7;

   typedef enum logic [4:0] {
      S_IDLE   = 5'd0,    /* quiet: waits for a command */
      S_OP     = 5'd1,    /* do it */
      S_CTL1   = 5'd2,    /* ChannelControl: FLUSH */
      S_CTL2   = 5'd3,    /* ChannelControl: RUN, PAUSE, WAKE */
      S_RUN    = 5'd4,    /* the walk's head */
      S_FETCH  = 5'd5,    /* read the descriptor */
      S_EXEC   = 5'd6,
      S_IN_RD  = 5'd7,    /* a staging line ... */
      S_IN_WR  = 5'd8,    /* ... to guest memory */
      S_OUT_RD = 5'd9,    /* a guest line ... */
      S_OUT_WR = 5'd10,   /* ... to staging */
      S_QST    = 5'd11,   /* STORE_QUAD to RAM */
      S_QLD    = 5'd12,   /* LOAD_QUAD from RAM */
      S_QWB    = 5'd13,   /* LOAD_QUAD: the value into the descriptor's cmdDep */
      S_FIN    = 5'd14,   /* command end: wait, branch, interrupt */
      S_WB     = 5'd15,   /* res_count / xferStatus write-back */
      S_BLOCK  = 5'd16,
      /* the RTL device */
      S_DEV_IN  = 5'd17,  /* gather its bytes ... */
      S_DEV_WR  = 5'd18,  /* ... and write the line */
      S_DEV_RD  = 5'd19,  /* read a line ... */
      S_DEV_OUT = 5'd20   /* ... and hand it out */
   } state_t;

   state_t        r_state, n_state;
   logic [23:0]   r_seq, n_seq;
   logic [7:0]    r_op, n_op;
   logic [31:0]   r_data, n_data;
   logic          r_irq, n_irq;
   logic          r_newx, n_newx;
   logic          r_quad, n_quad;         /* the ARM has a register quad to do */
   logic          r_to_ctl1, n_to_ctl1;   /* a ChannelControl write goes on when the walk blocks */
   logic          r_flush, n_flush;       /* the write-back is FLUSH's */
   /* the channel */
   logic [15:0]   r_stat, n_stat;
   logic [31:0]   r_ptr, n_ptr;
   logic [15:0]   r_int_sel, n_int_sel;   /* {mask[7:0], value[7:0]} */
   logic [15:0]   r_br_sel, n_br_sel;
   logic [15:0]   r_wt_sel, n_wt_sel;
   logic          r_paused, n_paused;
   /* the command */
   logic [31:0]   r_daddr, n_daddr;       /* its descriptor */
   logic [3:0]    r_cmd, n_cmd;
   logic [2:0]    r_key, n_key;
   logic [7:0]    r_bits, n_bits;         /* i, b, w */
   logic [15:0]   r_req, n_req;
   logic [31:0]   r_arg, n_arg;
   logic          r_busy, n_busy;         /* in progress */
   logic [31:0]   r_addr, n_addr;
   logic [15:0]   r_len, n_len;
   logic [15:0]   r_res, n_res;
   logic [16:0]   r_boff, n_boff;         /* the staging offset of r_addr */
   /* the mover */
   logic [31:0]   r_ma, n_ma;             /* guest address */
   logic [16:0]   r_mb, n_mb;             /* staging offset: the same low 4 bits */
   logic [15:0]   r_mn, n_mn;             /* bytes left */
   logic [127:0]  r_line, n_line;
   /* the RTL device */
   logic [15:0]   r_dmask, n_dmask;       /* the bytes of r_line gathered */
   logic [3:0]    r_dwait, n_dwait;       /* cycles the device has had nothing to do */
   logic          r_regop, n_regop;       /* the op is reg_*'s */

   wire w_active = r_stat[ACTIVE] & !r_stat[DEAD];
   wire w_is_in = (r_cmd == CMD_INPUT_MORE) | (r_cmd == CMD_INPUT_LAST);
   wire w_is_data = !r_cmd[3] & !r_cmd[2];
   wire w_want = r_busy & (r_len != 16'd0) & w_is_data & w_active;

   /* a guest address: RAM, the ROM's mirrors (read only), or nothing (reads
    * all ones; a write is dropped) */
   function automatic logic is_ram(input logic [31:0] a);
      is_ram = ({4'd0, a} < 36'(`PPC_RAM_TOP));
   endfunction // is_ram
   function automatic logic is_rom(input logic [31:0] a);
      is_rom = (a[31:24] == 8'hff);
   endfunction // is_rom
   function automatic logic [`PA_WIDTH-1:0] ddr_line(input logic [31:0] a);
      ddr_line = is_rom(a) ? {4'd0, (ROM_DDR | {10'd0, a[21:4], 4'd0})} : {4'd0, a[31:4], 4'd0};
   endfunction // ddr_line

   /* a wait / branch / interrupt field's condition: 0 never, 1 if the selected
    * status bits match, 2 if they do not, 3 always */
   function automatic logic sel_cond(input logic [1:0] f, input logic [7:0] s, input logic [15:0] mv);
      logic t_m;
      t_m = ((s & mv[15:8]) == (mv[7:0] & mv[15:8]));
      sel_cond = (f == 2'd0) ? 1'b0 : (f == 2'd1) ? t_m : (f == 2'd2) ? !t_m : 1'b1;
   endfunction // sel_cond

   wire w_wait = (r_cmd != CMD_STOP) & sel_cond(r_bits[1:0], r_stat[7:0], r_wt_sel);
   wire w_branch = (r_cmd != CMD_STOP) & sel_cond(r_bits[3:2], r_stat[7:0], r_br_sel);
   wire w_int = (r_cmd != CMD_STOP) & sel_cond(r_bits[5:4], r_stat[7:0], r_int_sel);

   wire w_cmd = (cmd[31:8] != r_seq);
   wire w_in = w_want & w_is_in;
   wire w_out = w_want & !w_is_in;
   /* a command stalled on its wait condition goes on when that clears */
   wire w_unstall = w_active & !r_stat[PAUSE] & r_busy & (r_len == 16'd0) & !w_wait;
   wire [127:0] w_dbyte = {120'd0, in_byte} << {r_addr[3:0], 3'd0};
   wire [15:0] w_dlane = 16'd1 << r_addr[3:0];

   /* the mover's chunk: to the end of the line or of the bytes */
   wire [4:0] w_to_eol = 5'd16 - {1'b0, r_ma[3:0]};
   wire w_last = (r_mn <= {11'd0, w_to_eol});
   wire [4:0] w_n = w_last ? r_mn[4:0] : w_to_eol;
   wire [15:0] w_mv_mask = 16'((32'd1 << w_n) - 32'd1) << r_ma[3:0];

   /* quads */
   wire [2:0] w_qsize = r_req[2] ? 3'd4 : r_req[1] ? 3'd2 : 3'd1;
   wire [31:0] w_qaddr = {r_addr[31:2], (r_req[2] ? 2'd0 : r_req[1] ? {r_addr[1], 1'b0} : r_addr[1:0])};
   wire [3:0] w_qmask = r_req[2] ? 4'hf : r_req[1] ? 4'h3 : 4'h1;
   wire [31:0] w_qval = 32'(mem_rsp_load_data >> {r_addr[3:0], 3'd0});
   wire [31:0] w_qval_sz = r_req[2] ? w_qval : r_req[1] ? {16'd0, w_qval[15:0]} : {24'd0, w_qval[7:0]};

   /* ChannelControl {mask, value} */
   wire [15:0] w_cm = r_data[31:16];
   wire [15:0] w_cv = r_data[15:0];

   always_comb
     begin
	n_state = r_state;
	n_seq = r_seq;
	n_op = r_op;
	n_data = r_data;
	irq = 1'b0;
	n_irq = r_irq;
	n_newx = r_newx;
	n_quad = r_quad;
	n_to_ctl1 = r_to_ctl1;
	n_flush = r_flush;
	n_stat = r_stat;
	n_ptr = r_ptr;
	n_int_sel = r_int_sel;
	n_br_sel = r_br_sel;
	n_wt_sel = r_wt_sel;
	n_paused = r_paused;
	n_daddr = r_daddr;
	n_cmd = r_cmd;
	n_key = r_key;
	n_bits = r_bits;
	n_req = r_req;
	n_arg = r_arg;
	n_busy = r_busy;
	n_addr = r_addr;
	n_len = r_len;
	n_res = r_res;
	n_boff = r_boff;
	n_ma = r_ma;
	n_mb = r_mb;
	n_mn = r_mn;
	n_line = r_line;
	n_dmask = r_dmask;
	n_dwait = r_dwait;
	n_regop = r_regop;
	reg_done = 1'b0;
	in_ready = 1'b0;
	out_valid = 1'b0;
	mem_req_valid = 1'b0;
	mem_req_addr = 'd0;
	mem_req_opcode = 5'd4;
	mem_req_store_data = r_line;
	mem_req_mask = 16'hffff;
	case(r_state)
	  S_IDLE:
	    begin
	       n_dmask = 16'd0;
	       n_dwait = 4'd0;
	       if(w_cmd)
		 begin
		    n_seq = cmd[31:8];
		    n_op = cmd[7:0];
		    n_data = cmd_data;
		    n_irq = 1'b0;
		    n_newx = 1'b0;
		    n_state = S_OP;
		 end
	       else if(dev_hw)
		 begin
		    if(dev_drq != r_stat[5])
		      begin
			 n_stat[7:0] = {2'd0, dev_drq, 5'd0};
		      end
		    else if(reg_valid & !r_regop)
		      begin
			 n_regop = 1'b1;
			 n_op = reg_op;
			 n_data = reg_data;
			 n_state = S_OP;
		      end
		    else if(r_regop)
		      begin
			 reg_done = 1'b1;
			 n_regop = 1'b0;
		      end
		    else if(w_unstall)
		      begin
			 n_state = S_FIN;
		      end
		    else if(w_in & in_valid)
		      begin
			 n_state = S_DEV_IN;
		      end
		    else if(w_out & out_ready)
		      begin
			 n_state = S_DEV_RD;
		      end
		 end // if (dev_hw)
	    end
	  S_OP:
	    begin
	       n_state = S_IDLE;
	       case(r_op)
		 OP_CTL:
		   begin
		      n_stat[7:0] = (r_stat[7:0] & ~w_cm[7:0]) | (w_cv[7:0] & w_cm[7:0]);
		      n_state = S_CTL1;
		      /* a command stalled on its wait condition may now go on */
		      if((w_cm[7:0] != 8'd0) & w_active & r_busy & (r_len == 16'd0) & !r_stat[PAUSE])
			begin
			   n_to_ctl1 = 1'b1;
			   n_state = S_RUN;
			end
		   end
		 OP_PTR:
		   begin
		      n_ptr = r_stat[ACTIVE] ? r_ptr : r_data;
		   end
		 OP_INTSEL:
		   begin
		      n_int_sel = {r_data[23:16], r_data[7:0]};
		   end
		 OP_BRSEL:
		   begin
		      n_br_sel = {r_data[23:16], r_data[7:0]};
		   end
		 OP_WTSEL:
		   begin
		      n_wt_sel = {r_data[23:16], r_data[7:0]};
		   end
		 OP_STAT:
		   begin
		      n_stat = (r_stat & ~w_cm) | (w_cv & w_cm);
		   end
		 OP_MOVED:
		   begin
		      n_ma = r_addr;
		      n_mb = r_boff;
		      n_mn = r_data[15:0];
		      if(w_want & (r_data[15:0] <= r_len))
			begin
			   n_addr = r_addr + {16'd0, r_data[15:0]};
			   n_boff = r_boff + {1'b0, r_data[15:0]};
			   n_len = r_len - r_data[15:0];
			   n_res = r_res - r_data[15:0];
			   n_state = (w_is_in & (r_data[15:0] != 16'd0)) ? S_IN_RD : S_RUN;
			end
		      else
			begin
			   n_state = S_RUN;
			end
		   end
		 OP_QUAD:
		   begin
		      if(r_quad)
			begin
			   n_quad = 1'b0;
			   n_state = S_FIN;
			   if(r_cmd == CMD_LOAD_QUAD)
			     begin
				/* the branch below takes the new cmdDep, as from memory */
				n_arg = is_ram(r_daddr) ? r_data : r_arg;
				n_state = S_QWB;
			     end
			end
		   end
		 default:
		   begin
		   end
	       endcase // case (r_op)
	    end
	  S_CTL1:
	    begin
	       n_stat[FLUSH] = w_cm[FLUSH] ? 1'b0 : r_stat[FLUSH];
	       n_state = S_CTL2;
	       if(w_cm[FLUSH] & w_cv[FLUSH] & w_is_in & w_active)
		 begin
		    n_stat[FLUSH] = 1'b1;
		    n_flush = 1'b1;
		    n_state = S_WB;
		 end
	    end
	  S_CTL2:
	    begin
	       n_state = S_IDLE;
	       if(w_cm[RUN])
		 begin
		    if(w_cv[RUN])
		      begin
			 n_stat[PAUSE] = (w_cm[PAUSE] & !w_cv[PAUSE]) ? 1'b0 : r_stat[PAUSE];
			 if(!r_stat[ACTIVE])
			   begin
			      n_stat[RUN] = 1'b1;
			      if(!n_stat[PAUSE])
				begin
				   n_stat[ACTIVE] = 1'b1;
				   n_len = 16'd0;
				   n_busy = 1'b0;
				   n_quad = 1'b0;
				   n_state = S_RUN;
				end
			   end
		      end
		    else
		      begin
			 if(r_stat[ACTIVE])
			   begin
			      irq = w_int;
			      n_irq = r_irq | w_int;
			      n_busy = 1'b0;
			      n_quad = 1'b0;
			   end
			 n_stat[RUN] = 1'b0;
			 n_stat[ACTIVE] = 1'b0;
			 n_stat[DEAD] = 1'b0;
		      end
		 end
	       else if(w_cm[PAUSE])
		 begin
		    if(w_cv[PAUSE])
		      begin
			 n_paused = r_paused | r_stat[ACTIVE];
			 n_stat[PAUSE] = 1'b1;
			 n_stat[ACTIVE] = 1'b0;
		      end
		    else
		      begin
			 n_stat[PAUSE] = 1'b0;
			 if(!r_stat[ACTIVE] & r_paused)
			   begin
			      n_paused = 1'b0;
			      n_stat[ACTIVE] = 1'b1;
			      n_state = S_RUN;
			   end
		      end
		 end
	       else if(w_cm[WAKE] & w_cv[WAKE] & !r_stat[ACTIVE])
		 begin
		    n_stat[ACTIVE] = 1'b1;
		    n_state = r_stat[PAUSE] ? S_IDLE : S_RUN;
		 end
	    end
	  S_RUN:
	    begin
	       /* a register quad is the ARM's: wait for its op 48 */
	       n_state = (!w_active | r_quad) ? S_BLOCK :
			 !r_busy ? S_FETCH :
			 (r_len != 16'd0) ? S_BLOCK : S_FIN;
	    end
	  S_FETCH:
	    begin
	       mem_req_valid = is_ram(r_ptr) | is_rom(r_ptr);
	       mem_req_addr = ddr_line(r_ptr);
	       if(mem_rsp_valid | !mem_req_valid)
		 begin
		    n_daddr = {r_ptr[31:4], 4'd0};
		    n_req = mem_req_valid ? mem_rsp_load_data[15:0] : 16'hffff;
		    n_bits = mem_req_valid ? mem_rsp_load_data[23:16] : 8'hff;
		    n_key = mem_req_valid ? mem_rsp_load_data[26:24] : 3'h7;
		    n_cmd = mem_req_valid ? mem_rsp_load_data[31:28] : 4'hf;
		    n_addr = mem_rsp_load_data[63:32];
		    n_arg = mem_rsp_load_data[95:64];
		    n_stat[WAKE] = 1'b0;
		    n_state = S_EXEC;
		 end
	    end
	  S_EXEC:
	    begin
	       n_len = 16'd0;
	       n_res = r_req;
	       n_ma = r_addr;
	       n_mb = {13'd0, r_addr[3:0]};
	       n_mn = r_req;
	       n_boff = {13'd0, r_addr[3:0]};
	       if(w_is_data & (r_key == 3'd0))
		 begin
		    if(r_req == 16'd0)
		      begin
			 n_state = S_FIN;
		      end
		    else
		      begin
			 n_len = r_req;
			 n_busy = 1'b1;
			 n_newx = 1'b1;
			 n_state = (w_is_in | dev_hw) ? S_BLOCK : S_OUT_RD;
		      end
		 end
	       else if((r_cmd == CMD_STORE_QUAD) | (r_cmd == CMD_LOAD_QUAD))
		 begin
		    n_addr = w_qaddr;
		    if(is_ram(w_qaddr))
		      begin
			 n_state = (r_cmd == CMD_STORE_QUAD) ? S_QST : S_QLD;
		      end
		    else
		      begin
			 n_quad = 1'b1;
			 n_state = S_BLOCK;
		      end
		 end
	       else if(r_cmd == CMD_NOP)
		 begin
		    n_state = S_FIN;
		 end
	       else if(r_cmd == CMD_STOP)
		 begin
		    n_stat[ACTIVE] = 1'b0;
		    n_stat[FLUSH] = 1'b0;
		    n_stat[BT] = 1'b0;
		    n_busy = 1'b0;
		    n_state = S_BLOCK;
		 end
	       else
		 begin
		    /* an unknown command, or a key no GC device uses */
		    n_stat[DEAD] = 1'b1;
		    n_stat[ACTIVE] = 1'b0;
		    n_state = S_BLOCK;
		 end
	    end
	  S_IN_RD:
	    begin
	       mem_req_valid = 1'b1;
	       mem_req_addr = {4'd0, IN_PA[31:17], r_mb[16:4], 4'd0};
	       if(mem_rsp_valid)
		 begin
		    n_line = mem_rsp_load_data;
		    n_state = S_IN_WR;
		 end
	    end
	  S_IN_WR:
	    begin
	       mem_req_valid = is_ram(r_ma);
	       mem_req_addr = ddr_line(r_ma);
	       mem_req_opcode = 5'd7;
	       mem_req_mask = w_mv_mask;
	       if(mem_rsp_valid | !mem_req_valid)
		 begin
		    n_ma = r_ma + {27'd0, w_n};
		    n_mb = r_mb + {12'd0, w_n};
		    n_mn = r_mn - {11'd0, w_n};
		    n_state = w_last ? S_RUN : S_IN_RD;
		 end
	    end
	  S_OUT_RD:
	    begin
	       mem_req_valid = is_ram(r_ma) | is_rom(r_ma);
	       mem_req_addr = ddr_line(r_ma);
	       if(mem_rsp_valid | !mem_req_valid)
		 begin
		    n_line = mem_req_valid ? mem_rsp_load_data : {128{1'b1}};
		    n_state = S_OUT_WR;
		 end
	    end
	  S_OUT_WR:
	    begin
	       mem_req_valid = 1'b1;
	       mem_req_addr = {4'd0, OUT_PA[31:17], r_mb[16:4], 4'd0};
	       mem_req_opcode = 5'd7;
	       if(mem_rsp_valid)
		 begin
		    n_ma = r_ma + {27'd0, w_n};
		    n_mb = r_mb + {12'd0, w_n};
		    n_mn = r_mn - {11'd0, w_n};
		    n_state = w_last ? S_BLOCK : S_OUT_RD;
		 end
	    end
	  S_QST:
	    begin
	       mem_req_valid = 1'b1;
	       mem_req_addr = ddr_line(r_addr);
	       mem_req_opcode = 5'd7;
	       mem_req_store_data = {96'd0, r_arg} << {r_addr[3:0], 3'd0};
	       mem_req_mask = {12'd0, w_qmask} << r_addr[3:0];
	       if(mem_rsp_valid)
		 begin
		    n_state = S_FIN;
		 end
	    end
	  S_QLD:
	    begin
	       mem_req_valid = 1'b1;
	       mem_req_addr = ddr_line(r_addr);
	       if(mem_rsp_valid)
		 begin
		    n_arg = is_ram(r_daddr) ? w_qval_sz : r_arg;
		    n_state = S_QWB;
		 end
	    end
	  S_QWB:
	    begin
	       mem_req_valid = is_ram(r_daddr);
	       mem_req_addr = ddr_line(r_daddr);
	       mem_req_opcode = 5'd7;
	       mem_req_store_data = {32'd0, r_arg, 64'd0};
	       mem_req_mask = 16'h0f00;
	       if(mem_rsp_valid | !mem_req_valid)
		 begin
		    n_state = S_FIN;
		 end
	    end
	  S_FIN:
	    begin
	       if(w_wait)
		 begin
		    n_busy = 1'b1;     /* stalls here, with nothing left to move */
		    n_state = S_BLOCK;
		 end
	       else
		 begin
		    n_stat[BT] = w_branch;
		    n_ptr = w_branch ? r_arg : (r_ptr + 32'd16);
		    n_busy = 1'b0;
		    n_state = S_WB;
		 end
	    end
	  S_WB:
	    begin
	       mem_req_valid = is_ram(r_daddr) & (r_cmd != CMD_STOP);
	       mem_req_addr = ddr_line(r_daddr);
	       mem_req_opcode = 5'd7;
	       mem_req_store_data = {r_stat[15:11], 1'b1, r_stat[9:0], r_res, 96'd0};
	       mem_req_mask = (r_cmd == CMD_NOP) ? 16'hc000 : 16'hf000;
	       if(mem_rsp_valid | !mem_req_valid)
		 begin
		    n_stat[FLUSH] = 1'b0;
		    n_stat[BT] = 1'b0;
		    n_flush = 1'b0;
		    irq = w_int & !r_flush;
		    n_irq = r_irq | irq;
		    n_state = r_flush ? S_CTL2 : S_RUN;
		 end
	    end
	  S_DEV_IN:
	    begin
	       in_ready = 1'b1;
	       n_ma = r_addr;       /* the line is r_dmask's: any address in it */
	       if(in_valid)
		 begin
		    n_line = (r_line & ~({120'd0, 8'hff} << {r_addr[3:0], 3'd0})) | w_dbyte;
		    n_dmask = r_dmask | w_dlane;
		    n_dwait = 4'd0;
		    n_addr = r_addr + 32'd1;
		    n_len = r_len - 16'd1;
		    n_res = r_res - 16'd1;
		    n_state = ((r_addr[3:0] == 4'd15) | (r_len == 16'd1)) ? S_DEV_WR : S_DEV_IN;
		 end
	       else
		 begin
		    /* a pause in the stream: what came goes to memory */
		    n_dwait = r_dwait + 4'd1;
		    n_ma = r_ma;
		    if((r_dwait == 4'd7) | reg_valid)
		      begin
			 n_state = (r_dmask == 16'd0) ? S_IDLE : S_DEV_WR;
		      end
		 end
	    end
	  S_DEV_WR:
	    begin
	       mem_req_valid = is_ram(r_ma);
	       mem_req_addr = ddr_line(r_ma);
	       mem_req_opcode = 5'd7;
	       mem_req_mask = r_dmask;
	       if(mem_rsp_valid | !mem_req_valid)
		 begin
		    n_state = (r_len == 16'd0) ? S_RUN : S_IDLE;
		 end
	    end
	  S_DEV_RD:
	    begin
	       mem_req_valid = is_ram(r_addr) | is_rom(r_addr);
	       mem_req_addr = ddr_line(r_addr);
	       if(mem_rsp_valid | !mem_req_valid)
		 begin
		    n_line = mem_req_valid ? mem_rsp_load_data : {128{1'b1}};
		    n_state = S_DEV_OUT;
		 end
	    end
	  S_DEV_OUT:
	    begin
	       out_valid = 1'b1;
	       if(out_ready)
		 begin
		    n_dwait = 4'd0;
		    n_addr = r_addr + 32'd1;
		    n_len = r_len - 16'd1;
		    n_res = r_res - 16'd1;
		    n_state = (r_len == 16'd1) ? S_RUN : (r_addr[3:0] == 4'd15) ? S_IDLE : S_DEV_OUT;
		 end
	       else
		 begin
		    n_dwait = r_dwait + 4'd1;
		    n_state = ((r_dwait == 4'd15) | reg_valid) ? S_IDLE : S_DEV_OUT;
		 end
	    end
	  S_BLOCK:
	    begin
	       n_to_ctl1 = 1'b0;
	       n_state = r_to_ctl1 ? S_CTL1 : S_IDLE;
	    end
	  default:
	    begin
	       n_state = S_IDLE;
	    end
	endcase // case (r_state)
     end // always_comb

   always_ff @(posedge clk)
     begin
	if(reset)
	  begin
	     r_state <= S_IDLE;
	     r_seq <= 24'd0;
	     r_op <= 8'd0;
	     r_data <= 32'd0;
	     r_irq <= 1'b0;
	     r_newx <= 1'b0;
	     r_quad <= 1'b0;
	     r_to_ctl1 <= 1'b0;
	     r_flush <= 1'b0;
	     r_stat <= 16'd0;
	     r_ptr <= 32'd0;
	     r_int_sel <= 16'd0;
	     r_br_sel <= 16'd0;
	     r_wt_sel <= 16'd0;
	     r_paused <= 1'b0;
	     r_daddr <= 32'd0;
	     r_cmd <= 4'd0;
	     r_key <= 3'd0;
	     r_bits <= 8'd0;
	     r_req <= 16'd0;
	     r_arg <= 32'd0;
	     r_busy <= 1'b0;
	     r_addr <= 32'd0;
	     r_len <= 16'd0;
	     r_res <= 16'd0;
	     r_boff <= 17'd0;
	     r_ma <= 32'd0;
	     r_mb <= 17'd0;
	     r_mn <= 16'd0;
	     r_line <= 128'd0;
	     r_dmask <= 16'd0;
	     r_dwait <= 4'd0;
	     r_regop <= 1'b0;
	  end
	else
	  begin
	     r_state <= n_state;
	     r_seq <= n_seq;
	     r_op <= n_op;
	     r_data <= n_data;
	     r_irq <= n_irq;
	     r_newx <= n_newx;
	     r_quad <= n_quad;
	     r_to_ctl1 <= n_to_ctl1;
	     r_flush <= n_flush;
	     r_stat <= n_stat;
	     r_ptr <= n_ptr;
	     r_int_sel <= n_int_sel;
	     r_br_sel <= n_br_sel;
	     r_wt_sel <= n_wt_sel;
	     r_paused <= n_paused;
	     r_daddr <= n_daddr;
	     r_cmd <= n_cmd;
	     r_key <= n_key;
	     r_bits <= n_bits;
	     r_req <= n_req;
	     r_arg <= n_arg;
	     r_busy <= n_busy;
	     r_addr <= n_addr;
	     r_len <= n_len;
	     r_res <= n_res;
	     r_boff <= n_boff;
	     r_ma <= n_ma;
	     r_mb <= n_mb;
	     r_mn <= n_mn;
	     r_line <= n_line;
	     r_dmask <= n_dmask;
	     r_dwait <= n_dwait;
	     r_regop <= n_regop;
	  end
     end // always_ff

   /* the sequence number reads done only when quiet (a new command may be in
    * cmd already: its seq is not r_seq) */
   wire w_quiet = (r_state == S_IDLE);
   assign stat0 = {(w_quiet ? r_seq : (r_seq - 24'd1)), 1'b0, w_is_data, r_newx, r_irq,
		   (r_quad & (r_cmd == CMD_LOAD_QUAD)), (r_quad & (r_cmd == CMD_STORE_QUAD)),
		   (w_want & !w_is_in), (w_want & w_is_in)};
   assign stat1 = {12'd0, r_boff[3:0], (r_quad ? {13'd0, w_qsize} : r_len)};
   assign stat2 = {r_stat, r_res};
   assign stat3 = r_ptr;
   assign stat4 = r_addr;
   assign stat5 = r_arg;

   assign out_byte = 8'(r_line >> {r_addr[3:0], 3'd0});
   assign in_want = w_in;
   assign out_want = w_out;
   assign quiet = w_quiet & !w_cmd & !reg_valid & !r_regop & (dev_drq == r_stat[5]) & !w_unstall & !r_quad;

endmodule // dbdma_engine

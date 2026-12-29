// -----------------------------------------------------------------------------
// ncr53c94.sv -- Curio's 53C94 SCSI cell, initiator only: powermac-sim's
// mac_53c94.cc (the reference: the same states under the same names), with the
// target on the ARM (DBDMA_RTL_PLAN.md, "Contract for 2c").
//
// mac_53c94.cc's structure and its command, state and status names follow
// MAME's src/devices/machine/ncr53c90.cpp, used under its BSD-3-Clause license:
//   license:BSD-3-Clause
//   copyright-holders:Olivier Galibert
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
// The chip keeps the bus: arbitration, selection, the phase, ATN, ACK, and the
// length of a message or CDB.  It asks the ARM when the target must decide:
//
//   req = {seq[7:0], op[1:0], id[2:0], atn, 1'b0, n[16:0]}
//      1 SELECT   the target id (it is in the present mask)
//      2 NEXT     the phase's bytes are used up; the n bytes the chip sent are
//                 in the OUT staging buffer
//      3 RESET    SCSI bus reset
//   ans = {seq[7:0], free, phase[2:0], 3'b0, count[16:0]}
//      the target's phase ({MSG, CD, IO}) and the bytes it gives -- they are in
//      the IN staging buffer -- or takes;  free: it left the bus
//
// An answer to an older seq is ignored.  While a request is out the chip's
// states that look at the target wait.
//
// Bytes move one at a time, BYTE cycles apart on the bus and one a cycle to or
// from the DMA channel (dbdma_engine.sv's device port).  A command ends only
// when the channel has taken or given all it can and its writes are visible
// (w_settled), so the interrupt never comes before the data.
//
// Not modeled: parity errors (the bytes come from memory), target mode,
// reselection, synchronous transfer.
// -----------------------------------------------------------------------------
`include "soc.vh"
module ncr53c94 #(parameter logic [31:0] IN_PA  = 32'h1e800000,
		  parameter logic [31:0] OUT_PA = 32'h1ec00000,
		  parameter int CLK_MHZ = `KANSAS_CLK_MHZ,
		  parameter int SEL_DIV = 1)      /* the testbench: a shorter select timeout */
  (input  logic                 clk,
   input  logic                 reset,
   /* a register access (curio_regs.sv): one cycle, when ready; rdata is
    * registered */
   output logic                 acc_ready,
   input  logic                 acc_valid,
   input  logic                 acc_store,
   input  logic [3:0]           acc_reg,
   input  logic [7:0]           acc_wdata,
   output logic [7:0]           acc_rdata,
   output logic                 irq,
   /* the DMA channel */
   output logic                 drq,
   output logic                 in_valid,
   output logic [7:0]           in_byte,
   input  logic                 in_ready,
   output logic                 out_ready,
   input  logic                 out_valid,
   input  logic [7:0]           out_byte,
   input  logic                 ch_in_want,
   input  logic                 ch_out_want,
   input  logic                 ch_quiet,
   /* the target, on the ARM */
   input  logic [7:0]           present,
   output logic [31:0]          req,
   input  logic [31:0]          ans,
   /* staging memory: held until mem_rsp_valid */
   output logic                 mem_req_valid,
   output logic [`PA_WIDTH-1:0] mem_req_addr,
   output logic [4:0]           mem_req_opcode,
   output logic [127:0]         mem_req_store_data,
   input  logic                 mem_rsp_valid,
   input  logic [127:0]         mem_rsp_load_data);

   localparam logic [6:0] CM_NOP = 7'h00, CM_FLUSH_FIFO = 7'h01, CM_RESET = 7'h02, CM_RESET_BUS = 7'h03,
			  CI_XFER = 7'h10, CI_COMPLETE = 7'h11, CI_MSG_ACCEPT = 7'h12, CI_PAD = 7'h18,
			  CI_SET_ATN = 7'h1a, CI_RESET_ATN = 7'h1b,
			  CD_SELECT = 7'h41, CD_SELECT_ATN = 7'h42, CD_SELECT_ATN_STOP = 7'h43,
			  CD_ENABLE_SEL = 7'h44, CD_DISABLE_SEL = 7'h45, CD_SELECT_ATN3 = 7'h46;
   localparam logic [7:0] I_SCSI_RESET = 8'h80, I_ILLEGAL = 8'h40, I_DISCONNECT = 8'h20, I_BUS = 8'h10,
			  I_FUNCTION = 8'h08;
   /* {MSG, CD, IO} */
   localparam logic [2:0] PH_DATA_IN = 3'd1, PH_COMMAND = 3'd2, PH_STATUS = 3'd3, PH_MSG_OUT = 3'd6,
			  PH_MSG_IN = 3'd7;
   localparam logic [1:0] OP_SELECT = 2'd1, OP_NEXT = 2'd2, OP_RESET = 2'd3;
   localparam logic [23:0] CHIP_ID = 24'h0c0000;

   localparam int TW = 27;
   localparam logic [TW-1:0] T_BYTE = TW'((100 * CLK_MHZ) / 1000);       /* Fast SCSI, 10 MB/s */
   localparam logic [TW-1:0] T_RESET = TW'(25 * CLK_MHZ);
   localparam logic [TW-1:0] T_ARB = TW'(((800 + 400 + 2400 + 800 + 400) * CLK_MHZ) / 1000);
   localparam logic [TW-1:0] T_SEL0 = TW'((250000 * CLK_MHZ) / SEL_DIV);
   localparam logic [TW-1:0] T_SELU = TW'((8192 * 40 * CLK_MHZ) / (1000 * SEL_DIV));   /* x STO x CCF */

   typedef enum logic [3:0] {
      IDLE          = 4'd0,
      BUS_RESET     = 4'd1,   /* RST asserted */
      ARB_WAIT_FREE = 4'd2,
      ARB           = 4'd3,
      SEL_WAIT      = 4'd4,   /* SEL asserted: an answer or the timeout */
      SEL_MSG       = 4'd5,   /* connected: send the message bytes */
      SEL_CDB       = 4'd6,   /* send the CDB until the phase changes */
      XFER_START    = 4'd7,   /* the target settles on a phase */
      XFER          = 4'd8,
      XFER_DRAIN    = 4'd9,
      PAD           = 4'd10,
      CPL_STATUS    = 4'd11,
      CPL_MSG       = 4'd12,
      ACCEPT_WAIT   = 4'd13,  /* Message Accepted: the next REQ or bus free */
      FINISH        = 4'd14,  /* the command ends with r_why once the channel settles */
      DISCONNECTED  = 4'd15   /* the same, for a target that left the bus */
   } state_t;
   typedef enum logic [1:0] { DMA_NONE = 2'd0, DMA_IN = 2'd1, DMA_OUT = 2'd2 } dma_dir_t;
   typedef enum logic [1:0] {
      A_IDLE  = 2'd0,
      A_FLUSH = 2'd1,         /* the last bytes sent go to staging first */
      A_WAIT  = 2'd2
   } ask_t;

   state_t        r_state, n_state;
   logic [TW-1:0] r_tmr, n_tmr;
   logic [7:0]    r_why, n_why;
   logic          r_flushq, n_flushq;       /* FINISH: drop the command queue too */
   /* the registers */
   logic [7:0]    r_cmd0, n_cmd0;
   logic [7:0]    r_cmd1, n_cmd1;
   logic [1:0]    r_ncmd, n_ncmd;
   logic          r_fresh, n_fresh;         /* r_cmd0 has not started */
   logic          r_need_nop, n_need_nop;
   logic [23:0]   r_tcount, n_tcount;
   logic [24:0]   r_tcounter, n_tcounter;
   logic          r_tc0, n_tc0;
   logic          r_gross, n_gross;
   logic [7:0]    r_istatus, n_istatus;
   logic [2:0]    r_seqst, n_seqst;         /* the sequence step, and as the FIFO flags show it */
   logic [2:0]    r_seqh, n_seqh;
   logic [2:0]    r_dest, n_dest;
   logic [7:0]    r_sto, n_sto;
   logic [2:0]    r_ccf, n_ccf;
   logic [7:0]    r_cfg1, n_cfg1;
   logic [7:0]    r_cfg2, n_cfg2;
   logic [7:0]    r_cfg3, n_cfg3;
   logic [7:0]    r_cfg4, n_cfg4;
   logic          r_latched, n_latched;
   logic [2:0]    r_phlatch, n_phlatch;
   logic [7:0]    r_rdata, n_rdata;
   /* the FIFO: the oldest byte is always byte 0 */
   logic [127:0]  r_fifo, n_fifo;
   logic [4:0]    r_nfifo, n_nfifo;
   /* the command */
   logic          r_init, n_init;           /* connected, as the initiator */
   logic          r_dma, n_dma;
   dma_dir_t      r_dir, n_dir;
   logic [2:0]    r_xph, n_xph;
   logic          r_moved, n_moved;
   logic [1:0]    r_nmsg, n_nmsg;
   /* the bus */
   logic          r_bsy, n_bsy;             /* a target holds it */
   logic [2:0]    r_ph, n_ph;
   logic          r_atn, n_atn;
   logic          r_ack, n_ack;             /* ACK held on a MESSAGE IN byte */
   logic [16:0]   r_avail, n_avail;         /* DATA: bytes left of the count */
   logic [16:0]   r_pos, n_pos;             /* bytes moved since the answer */
   logic [7:0]    r_b0, n_b0;               /* the message's or CDB's first two */
   logic [7:0]    r_b1, n_b1;
   logic          r_taken, n_taken;         /* STATUS taken, or a MESSAGE IN byte acknowledged */
   /* the mailbox */
   ask_t          r_ask, n_ask;
   logic [7:0]    r_seq, n_seq;
   logic [1:0]    r_op, n_op;
   logic [16:0]   r_reqn, n_reqn;
   logic          r_reqatn, n_reqatn;
   logic [2:0]    r_reqid, n_reqid;
   /* a staging line */
   logic [127:0]  r_line, n_line;
   logic          r_lv, n_lv;               /* IN: it holds r_pos's line */
   logic          r_lwr, n_lwr;             /* OUT: it is full, write it */
   logic          r_lrd, n_lrd;             /* IN: reading it ... */
   logic          r_lstale, n_lstale;       /* ... for a phase that is over */
   logic [12:0]   r_laddr, n_laddr;

   logic          t_push, t_pop, t_give, t_take, t_count, t_look, t_complete, t_popcmd;
   logic [7:0]    t_pushb, t_giveb, t_why;
   logic [127:0]  t_fifo;
   logic [4:0]    t_nfifo;

   wire w_in_ph = r_ph[0];
   wire w_xin = r_xph[0];
   wire [6:0] w_c = r_cmd0[6:0];
   wire [11:0] w_sel_units = {4'd0, r_sto} * {8'd0, (r_ccf == 3'd0), r_ccf};   /* a clock factor of 0 is 8 */
   wire w_stop = (w_c == CD_SELECT_ATN_STOP);
   wire w_empty = (r_nfifo == 5'd0);
   wire w_full = r_nfifo[4];
   wire w_fe = r_cfg2[6];

   /* what is left of the phase */
   wire [16:0] w_cdb_len = (r_b0[7:5] == 3'd0) ? 17'd6 : (r_b0[7:5] == 3'd1) ? 17'd10 : (r_b0[7:5] == 3'd2) ? 17'd10 :
	       (r_b0[7:5] == 3'd5) ? 17'd12 : 17'd6;
   wire [16:0] w_ext_len = (r_b1 > 8'd14) ? 17'd16 : (17'd2 + {9'd0, r_b1});
   wire [16:0] w_msg_len = (r_b0 == 8'd1) ? ((r_pos < 17'd2) ? 17'd2 : w_ext_len) :
	       (r_b0[7:4] == 4'd2) ? 17'd2 : 17'd1;
   wire w_is_cdb = (r_ph == PH_COMMAND);
   wire w_is_msgo = (r_ph == PH_MSG_OUT);
   wire w_is_data = !r_ph[2] & !r_ph[1];
   wire w_sent = (r_pos != 17'd0) & (w_is_cdb ? (r_pos == w_cdb_len) : (r_pos == w_msg_len));
   /* the target must decide: now (it has the CDB or the ACK), or only when the
    * chip next looks at it (as scsi_port_t::req) */
   wire w_ask_now = r_bsy & (r_taken | (w_is_cdb & w_sent));
   wire w_ask_look = r_bsy & ((w_is_data & (r_avail == 17'd0)) | (w_is_msgo & w_sent));
   wire w_port_idle = (r_ask == A_IDLE) & !w_ask_now;
   wire w_req = r_bsy & w_port_idle & !w_ask_look & !r_ack;
   /* a byte can cross: the IN byte is here, the OUT line has room */
   wire w_in_rdy = w_req & r_lv;
   wire w_out_rdy = w_req & !r_lwr & !r_lrd;
   wire [7:0] w_line_b = 8'(r_line >> {r_pos[3:0], 3'd0});

   /* the channel has done what it can for the command */
   wire w_settled = (r_dir == DMA_NONE) |
	(ch_quiet & ((r_dir == DMA_IN) ? (w_empty | !ch_in_want) : (r_tc0 | w_full | !ch_out_want)));

   wire w_ans_new = (r_ask == A_WAIT) & (ans[31:24] == r_seq) & !r_fresh;
   wire w_go = !acc_valid & !r_fresh & (r_tmr == 'd0);

   assign acc_ready = !r_fresh;
   assign acc_rdata = r_rdata;
   assign irq = (r_istatus != 8'd0);
   assign in_valid = (r_dir == DMA_IN) & !w_empty & !acc_valid;
   assign in_byte = r_fifo[7:0];
   assign out_ready = (r_dir == DMA_OUT) & !r_tc0 & !w_full & !acc_valid;
   assign drq = ((r_dir == DMA_IN) & !w_empty) | ((r_dir == DMA_OUT) & !r_tc0 & !w_full);
   assign req = {((r_ask == A_FLUSH) ? (r_seq - 8'd1) : r_seq), r_op, r_reqid, r_reqatn, 1'b0, r_reqn};

   wire w_valid_cmd = (w_c == CM_NOP) | (w_c == CM_FLUSH_FIFO) | (w_c == CM_RESET) | (w_c == CM_RESET_BUS) |
	(r_init & ((w_c == CI_XFER) | (w_c == CI_COMPLETE) | (w_c == CI_MSG_ACCEPT) | (w_c == CI_PAD) |
		   (w_c == CI_SET_ATN) | (w_c == CI_RESET_ATN))) |
	(!r_init & ((w_c == CD_SELECT) | (w_c == CD_SELECT_ATN) | (w_c == CD_SELECT_ATN_STOP) |
		    (w_c == CD_SELECT_ATN3) | (w_c == CD_ENABLE_SEL) | (w_c == CD_DISABLE_SEL)));
   wire w_dma_now = w_fe ? (r_tcount == 24'd0) : (r_tcount[15:0] == 16'd0);   /* zero counts as the maximum */
   wire [6:0] w_wc = acc_wdata[6:0];

   always_comb
     begin
	n_state = r_state;
	n_tmr = (r_tmr == 'd0) ? 'd0 : (r_tmr - 'd1);
	n_why = r_why;
	n_flushq = r_flushq;
	n_cmd0 = r_cmd0;
	n_cmd1 = r_cmd1;
	n_ncmd = r_ncmd;
	n_fresh = r_fresh;
	n_need_nop = r_need_nop;
	n_tcount = r_tcount;
	n_tcounter = r_tcounter;
	n_tc0 = r_tc0;
	n_gross = r_gross;
	n_istatus = r_istatus;
	n_seqst = r_seqst;
	n_seqh = r_seqh;
	n_dest = r_dest;
	n_sto = r_sto;
	n_ccf = r_ccf;
	n_cfg1 = r_cfg1;
	n_cfg2 = r_cfg2;
	n_cfg3 = r_cfg3;
	n_cfg4 = r_cfg4;
	n_latched = r_latched;
	n_phlatch = r_phlatch;
	n_rdata = r_rdata;
	n_init = r_init;
	n_dma = r_dma;
	n_dir = r_dir;
	n_xph = r_xph;
	n_moved = r_moved;
	n_nmsg = r_nmsg;
	n_bsy = r_bsy;
	n_ph = r_ph;
	n_atn = r_atn;
	n_ack = r_ack;
	n_avail = r_avail;
	n_pos = r_pos;
	n_b0 = r_b0;
	n_b1 = r_b1;
	n_taken = r_taken;
	n_ask = r_ask;
	n_seq = r_seq;
	n_op = r_op;
	n_reqn = r_reqn;
	n_reqatn = r_reqatn;
	n_reqid = r_reqid;
	n_line = r_line;
	n_lv = r_lv;
	n_lwr = r_lwr;
	n_lrd = r_lrd;
	n_lstale = r_lstale;
	n_laddr = r_laddr;
	t_push = 1'b0;
	t_pushb = w_line_b;
	t_pop = 1'b0;
	t_give = 1'b0;
	t_giveb = r_fifo[7:0];
	t_take = 1'b0;
	t_count = 1'b0;
	t_look = 1'b0;
	t_complete = 1'b0;
	t_why = r_why;
	t_popcmd = 1'b0;
	mem_req_valid = 1'b0;
	mem_req_addr = {4'd0, IN_PA[31:17], r_laddr, 4'd0};
	mem_req_opcode = 5'd4;
	mem_req_store_data = r_line;

	/* ---- the staging line ---- */
	if(r_lwr)
	  begin
	     /* r_pos is past the line when it is full, in it when an ask flushes it */
	     mem_req_valid = 1'b1;
	     mem_req_addr = {4'd0, OUT_PA[31:17], ((r_pos[3:0] == 4'd0) ? (r_pos[16:4] - 13'd1) : r_pos[16:4]), 4'd0};
	     mem_req_opcode = 5'd7;
	     n_lwr = !mem_rsp_valid;
	  end
	else if(r_lrd)
	  begin
	     mem_req_valid = 1'b1;
	     if(mem_rsp_valid)
	       begin
		  n_line = mem_rsp_load_data;
		  n_lv = !r_lstale;
		  n_lrd = 1'b0;
		  n_lstale = 1'b0;
	       end
	  end
	else if(r_bsy & w_in_ph & w_port_idle & !r_lv & !r_ack & !w_ask_look)
	  begin
	     n_lrd = 1'b1;
	     n_laddr = r_pos[16:4];
	  end

	/* ---- the sequencer ---- */
	if(r_fresh & !acc_valid)
	  begin
	     n_fresh = 1'b0;
	     if(!w_valid_cmd)
	       begin
		  t_complete = 1'b1;
		  t_why = I_ILLEGAL;
	       end
	     else
	       begin
		  if((w_c == CM_NOP) | (w_c[6:4] != 3'd0))
		    begin
		       n_dma = r_cmd0[7];
		       if(r_cmd0[7])
			 begin
			    n_tcounter = w_fe ? {w_dma_now, r_tcount} : {8'd0, w_dma_now, r_tcount[15:0]};
			    n_tc0 = 1'b0;
			 end
		    end
		  case(w_c)
		    CM_NOP:
		      begin
			 n_need_nop = 1'b0;
			 t_popcmd = 1'b1;
		      end
		    CM_FLUSH_FIFO:
		      begin
			 n_need_nop = 1'b0;
			 t_popcmd = 1'b1;
		      end
		    CM_RESET:
		      begin
			 n_state = IDLE;
			 n_tmr = 'd0;
			 n_init = 1'b0;
			 n_ncmd = 2'd0;
			 n_tcounter = {1'b0, CHIP_ID};
			 n_tcount = 24'd0;
			 n_ccf = 3'd2;
			 n_sto = 8'd0;
			 n_seqst = 3'd0;
			 n_seqh = 3'd0;
			 n_tc0 = 1'b0;
			 n_gross = 1'b0;
			 n_istatus = 8'd0;
			 n_cfg1 = {5'd0, r_cfg1[2:0]};
			 n_cfg2 = 8'd0;
			 n_cfg3 = 8'd0;
			 n_cfg4 = 8'd0;
			 n_latched = 1'b0;
			 n_dir = DMA_NONE;
			 n_atn = 1'b0;
			 n_flushq = 1'b0;
			 n_need_nop = 1'b1;
		      end
		    CM_RESET_BUS:
		      begin
			 n_init = 1'b0;
			 n_dir = DMA_NONE;
			 n_state = BUS_RESET;
			 n_tmr = T_RESET;
			 n_bsy = 1'b0;
			 n_ph = 3'd0;
			 n_atn = 1'b0;
			 n_ack = 1'b0;
			 n_taken = 1'b0;
			 n_lv = 1'b0;
			 n_lstale = n_lrd;
			 n_ask = A_WAIT;
			 n_seq = r_seq + 8'd1;
			 n_op = OP_RESET;
			 n_reqn = 17'd0;
		      end
		    CD_SELECT, CD_SELECT_ATN, CD_SELECT_ATN_STOP, CD_SELECT_ATN3:
		      begin
			 n_seqst = 3'd0;
			 n_seqh = 3'd0;
			 n_nmsg = (w_c == CD_SELECT) ? 2'd0 : (w_c == CD_SELECT_ATN3) ? 2'd3 : 2'd1;
			 n_dir = r_cmd0[7] ? DMA_OUT : DMA_NONE;
			 n_state = ARB_WAIT_FREE;
		      end
		    CD_ENABLE_SEL:
		      begin
			 t_popcmd = 1'b1;
		      end
		    CD_DISABLE_SEL:
		      begin
			 t_complete = 1'b1;
			 t_why = I_FUNCTION;
		      end
		    CI_XFER:
		      begin
			 n_state = XFER_START;
		      end
		    CI_COMPLETE:
		      begin
			 n_dir = r_cmd0[7] ? DMA_IN : DMA_NONE;
			 n_state = CPL_STATUS;
		      end
		    CI_MSG_ACCEPT:
		      begin
			 n_ack = 1'b0;
			 n_taken = r_taken | r_ack;
			 n_state = ACCEPT_WAIT;
		      end
		    CI_PAD:
		      begin
			 n_xph = r_ph;
			 n_state = PAD;
		      end
		    default: /* CI_SET_ATN, CI_RESET_ATN */
		      begin
			 n_atn = (w_c == CI_SET_ATN);
			 t_popcmd = 1'b1;
		      end
		  endcase // case (w_c)
	       end // else: !if(!w_valid_cmd)
	  end // if (r_fresh & !acc_valid)
	else if(w_go)
	  begin
	     case(r_state)
	       BUS_RESET:
		 begin
		    n_state = IDLE;
		    t_popcmd = r_cfg1[6];
		    t_complete = !r_cfg1[6];
		    t_why = I_SCSI_RESET;
		 end
	       ARB_WAIT_FREE:
		 begin
		    if(!r_bsy & (r_ask == A_IDLE))
		      begin
			 n_tmr = T_ARB;
			 n_state = ARB;
		      end
		 end
	       ARB:
		 begin
		    n_state = SEL_WAIT;
		    n_atn = (r_nmsg != 2'd0);
		    if(present[r_dest])
		      begin
			 n_ask = A_WAIT;
			 n_seq = r_seq + 8'd1;
			 n_op = OP_SELECT;
			 n_reqid = r_dest;
			 n_reqatn = (r_nmsg != 2'd0);
			 n_reqn = 17'd0;
		      end
		    else
		      begin
			 n_tmr = (r_sto == 8'd0) ? T_SEL0 : (T_SELU * {15'd0, w_sel_units});
		      end
		 end
	       SEL_WAIT:
		 begin
		    /* a present target's answer is below */
		    if(r_ask == A_IDLE)
		      begin
			 n_atn = 1'b0;
			 n_ncmd = 2'd0;
			 n_why = I_DISCONNECT;
			 n_state = FINISH;
		      end
		 end
	       SEL_MSG:
		 begin
		    t_look = 1'b1;
		    if(w_req & !w_is_msgo)
		      begin
			 n_why = I_FUNCTION | I_BUS;
			 n_state = FINISH;
		      end
		    else if(w_out_rdy & !w_empty)
		      begin
			 n_atn = ((r_nmsg == 2'd1) & !w_stop) ? 1'b0 : r_atn;
			 t_give = 1'b1;
			 t_pop = 1'b1;
			 n_nmsg = r_nmsg - 2'd1;
			 n_tmr = T_BYTE;
			 if(r_nmsg == 2'd1)
			   begin
			      n_seqst = w_stop ? 3'd1 : 3'd2;
			      n_seqh = w_stop ? 3'd1 : 3'd2;
			      n_why = I_FUNCTION | I_BUS;
			      n_state = w_stop ? FINISH : SEL_CDB;
			   end
		      end
		 end
	       SEL_CDB:
		 begin
		    t_look = 1'b1;
		    if(w_req & !w_is_cdb)
		      begin
			 if(w_settled)
			   begin
			      n_seqst = (w_empty & (!r_dma | r_tc0)) ? 3'd4 : r_seqh;
			      n_seqh = (w_empty & (!r_dma | r_tc0)) ? 3'd4 : r_seqh;
			      n_why = I_FUNCTION | I_BUS;
			      n_state = FINISH;
			   end
		      end
		    else if(w_out_rdy & !w_empty)
		      begin
			 n_seqst = 3'd3;
			 n_seqh = 3'd3;
			 t_give = 1'b1;
			 t_pop = 1'b1;
			 n_tmr = T_BYTE;
		      end
		 end
	       XFER_START:
		 begin
		    /* (a target that leaves here ends the command below) */
		    t_look = 1'b1;
		    if(w_req | (r_bsy & w_port_idle & r_ack))
		      begin
			 n_xph = r_ph;
			 n_dir = !r_dma ? DMA_NONE : w_in_ph ? DMA_IN : DMA_OUT;
			 n_moved = 1'b0;
			 n_state = XFER;
		      end
		 end
	       XFER:
		 begin
		    t_look = 1'b1;
		    if(w_req & (r_ph != r_xph))
		      begin
			 n_why = I_BUS;
			 n_state = (r_dir == DMA_IN) ? XFER_DRAIN : FINISH;
		      end
		    else if(w_req & w_xin)
		      begin
			 if(r_dma ? r_tc0 : (!w_empty & r_moved))
			   begin
			      n_why = I_BUS;
			      n_state = (r_dir == DMA_IN) ? XFER_DRAIN : FINISH;
			   end
			 else if(w_in_rdy & !w_full)
			   begin
			      t_take = 1'b1;
			      t_push = 1'b1;
			      t_count = 1'b1;
			      n_moved = 1'b1;
			      n_tmr = T_BYTE;
			      if(r_ph == PH_MSG_IN)
				begin
				   if(!r_dma | (r_tcounter == 25'd1))
				     begin
					/* the last byte's ACK stays up */
					n_ack = 1'b1;
					n_why = I_FUNCTION;
					n_state = FINISH;
				     end
				   else
				     begin
					n_taken = 1'b1;
				     end
				end
			   end
		      end // if (w_req & w_xin)
		    else if(w_req)
		      begin
			 if(w_empty)
			   begin
			      if(r_dma ? r_tc0 : r_moved)
				begin
				   n_why = I_BUS;
				   n_state = FINISH;
				end
			   end
			 else if(w_out_rdy)
			   begin
			      /* ATN drops before the last message byte */
			      if(w_is_msgo & (({20'd0, r_nfifo} + (r_dma ? r_tcounter : 25'd0)) == 25'd1))
				begin
				   n_atn = 1'b0;
				end
			      t_give = 1'b1;
			      t_pop = 1'b1;
			      n_moved = 1'b1;
			      n_tmr = T_BYTE;
			   end
		      end
		 end
	       XFER_DRAIN:
		 begin
		    if(w_empty)
		      begin
			 n_state = FINISH;
		      end
		 end
	       PAD:
		 begin
		    t_look = 1'b1;
		    if(w_req & (r_ph != r_xph))
		      begin
			 n_flushq = 1'b1;
			 n_why = I_BUS;
			 n_state = FINISH;
		      end
		    else if((w_xin ? w_in_rdy : w_out_rdy))
		      begin
			 t_take = w_xin;
			 t_give = !w_xin;
			 t_giveb = 8'd0;
			 t_count = 1'b1;
			 n_ack = (r_ph == PH_MSG_IN);
			 n_tmr = T_BYTE;
			 n_why = I_FUNCTION;
			 n_state = (!r_dma | (r_tcounter == 25'd1)) ? FINISH : PAD;
		      end
		 end
	       CPL_STATUS, CPL_MSG:
		 begin
		    t_look = 1'b1;
		    if(w_req & !w_full & (r_ph != ((r_state == CPL_STATUS) ? PH_STATUS : PH_MSG_IN)))
		      begin
			 n_flushq = 1'b1;
			 n_why = I_BUS;
			 n_state = FINISH;
		      end
		    else if(w_in_rdy & !w_full)
		      begin
			 t_take = 1'b1;
			 t_push = 1'b1;
			 t_count = 1'b1;
			 n_tmr = T_BYTE;
			 n_ack = (r_state == CPL_MSG);      /* held until Message Accepted */
			 n_why = I_FUNCTION;
			 n_state = (r_state == CPL_STATUS) ? CPL_MSG : FINISH;
		      end
		 end
	       ACCEPT_WAIT:
		 begin
		    t_look = 1'b1;
		    if(w_req)
		      begin
			 n_why = I_BUS;
			 n_state = FINISH;
		      end
		 end
	       FINISH:
		 begin
		    /* (the target may still be answering, but it stays connected) */
		    if(w_settled & w_port_idle)
		      begin
			 n_flushq = 1'b0;
			 n_ncmd = r_flushq ? 2'd0 : r_ncmd;
			 t_complete = 1'b1;
		      end
		 end
	       DISCONNECTED:
		 begin
		    if(w_settled)
		      begin
			 n_init = 1'b0;
			 n_ncmd = 2'd0;
			 n_flushq = 1'b0;
			 n_atn = 1'b0;
			 t_complete = 1'b1;
			 t_why = I_DISCONNECT;
		      end
		 end
	       default: /* IDLE */
		 begin
		 end
	     endcase // case (r_state)
	  end // if (w_go)

	/* ---- a byte on the bus ---- */
	if(t_take | t_give)
	  begin
	     n_pos = r_pos + 17'd1;
	     n_avail = r_avail - {16'd0, w_is_data};
	     n_taken = r_taken | n_taken | (r_ph == PH_STATUS);
	     n_lv = r_lv & (r_pos[3:0] != 4'd15);
	  end
	if(t_give)
	  begin
	     n_line = (r_line & ~({120'd0, 8'hff} << {r_pos[3:0], 3'd0})) | ({120'd0, t_giveb} << {r_pos[3:0], 3'd0});
	     n_lwr = (r_pos[3:0] == 4'd15);
	     n_b0 = (r_pos == 17'd0) ? t_giveb : r_b0;
	     n_b1 = (r_pos == 17'd1) ? t_giveb : r_b1;
	  end

	/* ---- the mailbox ---- */
	case(r_ask)
	  A_IDLE:
	    begin
	       if((w_ask_now | (w_ask_look & t_look)) & !r_lwr & !r_fresh)
		 begin
		    n_op = OP_NEXT;
		    n_seq = r_seq + 8'd1;
		    n_reqn = w_in_ph ? 17'd0 : r_pos;
		    n_reqatn = r_atn;
		    n_lwr = !w_in_ph & (r_pos[3:0] != 4'd0);
		    n_ask = A_FLUSH;
		 end
	    end
	  A_FLUSH:
	    begin
	       n_ask = r_lwr ? A_FLUSH : A_WAIT;
	    end
	  A_WAIT:
	    begin
	       if(w_ans_new)
		 begin
		    n_ask = A_IDLE;
		    if(r_op != OP_RESET)
		      begin
			 n_bsy = !ans[23];
			 n_ph = ans[23] ? 3'd0 : ans[22:20];
			 n_avail = ans[16:0];
			 n_pos = 17'd0;
			 n_taken = 1'b0;
			 n_lv = 1'b0;
			 if((r_op == OP_SELECT) & (r_state == SEL_WAIT))
			   begin
			      n_init = 1'b1;
			      n_state = (r_nmsg != 2'd0) ? SEL_MSG : SEL_CDB;
			   end
			 else if(ans[23] & r_init)
			   begin
			      n_state = DISCONNECTED;
			   end
		      end
		 end
	    end
	  default:
	    begin
	       n_ask = A_IDLE;
	    end
	endcase // case (r_ask)

	/* ---- the transfer counter: the target's bytes in, the channel's out ---- */
	if((t_count & r_dma) | (out_ready & out_valid))
	  begin
	     n_tcounter = r_tcounter - 25'd1;
	     n_tc0 = r_tc0 | (r_tcounter == 25'd1);
	  end

	/* ---- the end of a command: it keeps the command register until the
	 * interrupt status is read ---- */
	if(t_complete)
	  begin
	     n_state = IDLE;
	     n_istatus = r_istatus | t_why;
	     n_dir = DMA_NONE;
	     if(w_fe & !r_latched)
	       begin
		  n_phlatch = r_ph;
		  n_latched = 1'b1;
	       end
	  end

	/* ---- a register access: nothing above moves in this cycle but the bus ---- */
	if(acc_valid & acc_store)
	  begin
	     case(acc_reg)
	       4'h0:
		 begin
		    n_tcount[7:0] = acc_wdata;
		 end
	       4'h1:
		 begin
		    n_tcount[15:8] = acc_wdata;
		 end
	       4'h2:
		 begin
		    n_gross = r_gross | w_full;
		    t_push = !w_full;
		    t_pushb = acc_wdata;
		 end
	       4'h3:
		 begin
		    if(!(r_need_nop & (w_wc != CM_NOP) & (w_wc != CM_FLUSH_FIFO) & (w_wc != CM_RESET)))
		      begin
			 if((r_ncmd == 2'd0) | (w_wc == CM_RESET) | (w_wc == CM_RESET_BUS))
			   begin
			      n_cmd0 = acc_wdata;
			      n_ncmd = 2'd1;
			      n_fresh = 1'b1;
			   end
			 else if(r_ncmd == 2'd1)
			   begin
			      n_cmd1 = acc_wdata;
			      n_ncmd = 2'd2;
			   end
			 else
			   begin
			      n_gross = 1'b1;
			   end
		      end
		 end
	       4'h4:
		 begin
		    n_dest = acc_wdata[2:0];
		 end
	       4'h5:
		 begin
		    n_sto = acc_wdata;
		 end
	       4'h8:
		 begin
		    n_cfg1 = acc_wdata;
		 end
	       4'h9:
		 begin
		    n_ccf = acc_wdata[2:0];
		 end
	       4'hb:
		 begin
		    n_cfg2 = acc_wdata;
		 end
	       4'hc:
		 begin
		    n_cfg3 = acc_wdata;
		 end
	       4'hd:
		 begin
		    n_cfg4 = acc_wdata;
		 end
	       4'he:
		 begin
		    n_tcount[23:16] = acc_wdata;
		 end
	       default: /* 6, 7: the synchronous period and offset, which nothing reads */
		 begin
		 end
	     endcase // case (acc_reg)
	  end // if (acc_valid & acc_store)
	else if(acc_valid)
	  begin
	     n_rdata = 8'd0;
	     case(acc_reg)
	       4'h0:
		 begin
		    n_rdata = r_tcounter[7:0];
		 end
	       4'h1:
		 begin
		    n_rdata = r_tcounter[15:8];
		 end
	       4'h2:
		 begin
		    n_rdata = w_empty ? 8'd0 : r_fifo[7:0];
		    t_pop = !w_empty;
		 end
	       4'h3:
		 begin
		    n_rdata = r_cmd0;
		 end
	       4'h4:
		 begin
		    n_rdata = {irq, r_gross, 1'b0, r_tc0, 1'b0, (r_latched ? r_phlatch : r_ph)};
		 end
	       4'h5:
		 begin
		    n_rdata = r_istatus;
		    n_latched = 1'b0;
		    if(irq)
		      begin
			 n_gross = 1'b0;
			 n_istatus = 8'd0;
			 n_seqst = 3'd0;
			 t_popcmd = 1'b1;
		      end
		 end
	       4'h6:
		 begin
		    n_rdata = {5'd0, r_seqst};
		 end
	       4'h7:
		 begin
		    n_rdata = {r_seqh, r_nfifo};
		 end
	       4'h8:
		 begin
		    n_rdata = r_cfg1;
		 end
	       4'hb:
		 begin
		    n_rdata = r_cfg2;
		 end
	       4'hc:
		 begin
		    n_rdata = r_cfg3;
		 end
	       4'hd:
		 begin
		    n_rdata = r_cfg4;
		 end
	       4'he:
		 begin
		    n_rdata = w_fe ? r_tcounter[23:16] : 8'd0;
		 end
	       default:
		 begin
		 end
	     endcase // case (acc_reg)
	  end // if (acc_valid)

	if(t_popcmd & (r_ncmd != 2'd0))
	  begin
	     n_ncmd = r_ncmd - 2'd1;
	     n_cmd0 = r_ncmd[1] ? r_cmd1 : r_cmd0;
	     n_fresh = r_ncmd[1];
	  end

	/* ---- the FIFO: at most one byte out, then at most one in ---- */
	t_pop = t_pop | (in_valid & in_ready);
	t_fifo = t_pop ? {8'd0, r_fifo[127:8]} : r_fifo;
	t_nfifo = r_nfifo - {4'd0, t_pop};
	if(out_ready & out_valid)
	  begin
	     t_push = 1'b1;
	     t_pushb = out_byte;
	  end
	n_fifo = t_push ? ((t_fifo & ~({120'd0, 8'hff} << {t_nfifo[3:0], 3'd0})) |
			   ({120'd0, t_pushb} << {t_nfifo[3:0], 3'd0})) : t_fifo;
	n_nfifo = t_nfifo + {4'd0, t_push};
	if(r_fresh & !acc_valid & ((w_c == CM_FLUSH_FIFO) | (w_c == CM_RESET)))
	  begin
	     n_nfifo = 5'd0;
	  end
     end // always_comb

   always_ff @(posedge clk)
     begin
	if(reset)
	  begin
	     r_state <= IDLE;
	     r_tmr <= 'd0;
	     r_why <= 8'd0;
	     r_flushq <= 1'b0;
	     r_cmd0 <= 8'd0;
	     r_cmd1 <= 8'd0;
	     r_ncmd <= 2'd0;
	     r_fresh <= 1'b0;
	     r_need_nop <= 1'b0;
	     r_tcount <= 24'd0;
	     r_tcounter <= {1'b0, CHIP_ID};
	     r_tc0 <= 1'b0;
	     r_gross <= 1'b0;
	     r_istatus <= 8'd0;
	     r_seqst <= 3'd0;
	     r_seqh <= 3'd0;
	     r_dest <= 3'd0;
	     r_sto <= 8'd0;
	     r_ccf <= 3'd2;
	     r_cfg1 <= 8'd7;
	     r_cfg2 <= 8'd0;
	     r_cfg3 <= 8'd0;
	     r_cfg4 <= 8'd0;
	     r_latched <= 1'b0;
	     r_phlatch <= 3'd0;
	     r_rdata <= 8'd0;
	     r_fifo <= 128'd0;
	     r_nfifo <= 5'd0;
	     r_init <= 1'b0;
	     r_dma <= 1'b0;
	     r_dir <= DMA_NONE;
	     r_xph <= 3'd0;
	     r_moved <= 1'b0;
	     r_nmsg <= 2'd0;
	     r_bsy <= 1'b0;
	     r_ph <= 3'd0;
	     r_atn <= 1'b0;
	     r_ack <= 1'b0;
	     r_avail <= 17'd0;
	     r_pos <= 17'd0;
	     r_b0 <= 8'd0;
	     r_b1 <= 8'd0;
	     r_taken <= 1'b0;
	     r_ask <= A_IDLE;
	     r_seq <= 8'd0;
	     r_op <= 2'd0;
	     r_reqn <= 17'd0;
	     r_reqatn <= 1'b0;
	     r_reqid <= 3'd0;
	     r_line <= 128'd0;
	     r_lv <= 1'b0;
	     r_lwr <= 1'b0;
	     r_lrd <= 1'b0;
	     r_lstale <= 1'b0;
	     r_laddr <= 13'd0;
	  end
	else
	  begin
	     r_state <= n_state;
	     r_tmr <= n_tmr;
	     r_why <= n_why;
	     r_flushq <= n_flushq;
	     r_cmd0 <= n_cmd0;
	     r_cmd1 <= n_cmd1;
	     r_ncmd <= n_ncmd;
	     r_fresh <= n_fresh;
	     r_need_nop <= n_need_nop;
	     r_tcount <= n_tcount;
	     r_tcounter <= n_tcounter;
	     r_tc0 <= n_tc0;
	     r_gross <= n_gross;
	     r_istatus <= n_istatus;
	     r_seqst <= n_seqst;
	     r_seqh <= n_seqh;
	     r_dest <= n_dest;
	     r_sto <= n_sto;
	     r_ccf <= n_ccf;
	     r_cfg1 <= n_cfg1;
	     r_cfg2 <= n_cfg2;
	     r_cfg3 <= n_cfg3;
	     r_cfg4 <= n_cfg4;
	     r_latched <= n_latched;
	     r_phlatch <= n_phlatch;
	     r_rdata <= n_rdata;
	     r_fifo <= n_fifo;
	     r_nfifo <= n_nfifo;
	     r_init <= n_init;
	     r_dma <= n_dma;
	     r_dir <= n_dir;
	     r_xph <= n_xph;
	     r_moved <= n_moved;
	     r_nmsg <= n_nmsg;
	     r_bsy <= n_bsy;
	     r_ph <= n_ph;
	     r_atn <= n_atn;
	     r_ack <= n_ack;
	     r_avail <= n_avail;
	     r_pos <= n_pos;
	     r_b0 <= n_b0;
	     r_b1 <= n_b1;
	     r_taken <= n_taken;
	     r_ask <= n_ask;
	     r_seq <= n_seq;
	     r_op <= n_op;
	     r_reqn <= n_reqn;
	     r_reqatn <= n_reqatn;
	     r_reqid <= n_reqid;
	     r_line <= n_line;
	     r_lv <= n_lv;
	     r_lwr <= n_lwr;
	     r_lrd <= n_lrd;
	     r_lstale <= n_lstale;
	     r_laddr <= n_laddr;
	  end
     end // always_ff

endmodule // ncr53c94

// -----------------------------------------------------------------------------
// dbdma_engine.sv -- one Apple DBDMA channel (descriptor-based DMA, as in Grand
// Central): it fetches 16-byte descriptors from guest memory and runs them.
//
// Written from the DBDMA register and descriptor definitions (Linux
// asm/dbdma.h, for facts), QEMU's MIT-licensed hw/misc/macio/mac_dbdma.c
// (Fabrice Bellard, Jocelyn Mayer, Laurent Vivier; the
// order of a command's end: wait, write-back, interrupt, branch; the
// ChannelControl mask/value rules) and the instantiating code (curio_scsi.sv,
// powermac-sim's dbdma_rtl.hh / scsi_rtl.hh); behavior cross-referenced with
// powermac-sim's Mac board model by black-box tests (PROVENANCE.md).
//
// Parts of the behaviour follow MAME, used under its BSD-3-Clause license
// (mamedev/mame commit 48971e985f2864b47188130b35f3363df959f678):
//   src/mame/apple/dbdma.cpp, dbdma.h: a CommandPtr write to an inactive
//   channel starts the next activation there; the 8-bit select conditions;
//   a reserved command kills the channel without an interrupt; FLUSH writes an
//   active INPUT's status back.  Where the board model differs, the model
//   wins (PROVENANCE.md, "MAME and the oracle").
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
// Descriptor (little-endian, one 16-byte line):
//   [15:0] reqCount  [31:16] command  [63:32] address  [95:64] cmdDep
//   [111:96] resCount  [127:112] xferStatus
// command: [15:12] cmd, [10:8] key, [5:4] i, [3:2] b, [1:0] w.
//
// Two ways to reach the device:
//   dev_hw = 0: the ARM is the device (dbdma_rtl.hh).  It sends one command at a
//      time, cmd = {seq[23:0], op} with cmd_data; the engine works until it
//      blocks and then shows stat0 = {seq, flags}.  Ops: 00-18 a channel
//      register store, 40 set status bits ({mask[15:0], value[15:0]}), 44 the
//      device moved n bytes, 48 a device register quad is done (its loaded
//      value).  Data goes through the staging buffers: OUTPUT is copied to
//      OUT_PA before the ARM is told; INPUT bytes the ARM put at IN_PA are
//      copied to memory on op 44.  Byte k of a transfer is at staging offset
//      address[3:0] + k.
//   dev_hw = 1: the RTL device's byte streams (ncr53c94.sv, gc_sound.sv), the
//      channel registers from reg_valid; only op 48 comes on cmd.
//   stat0 flags: [0] waiting for INPUT bytes, [1] for the device to take OUTPUT
//      bytes, [2] a STORE_QUAD / [3] a LOAD_QUAD of a device register is
//      waiting (stat4 its address, stat1[2:0] its size, stat5 the data),
//      [4] an interrupt was raised, [5] a new transfer began (stat1 = {boff,
//      count}), [6] the current command is an INPUT or OUTPUT.
//   stat1 = {12'd0, address[3:0], the count left}; stat2[31:16] ChannelStatus;
//   stat3 CommandPtr.
// -----------------------------------------------------------------------------
`include "soc.vh"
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
   /* the device */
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
   /* memory: held until mem_rsp_valid */
   output logic                 mem_req_valid,
   output logic [`PA_WIDTH-1:0] mem_req_addr,
   output logic [4:0]           mem_req_opcode,
   output logic [127:0]         mem_req_store_data,
   output logic [15:0]          mem_req_mask,
   input  logic                 mem_rsp_valid,
   input  logic [127:0]         mem_rsp_load_data);

   /* ChannelStatus bits (asm/dbdma.h) */
   localparam int B_RUN = 15, B_PAUSE = 14, B_FLUSH = 13, B_WAKE = 12, B_DEAD = 11, B_ACTIVE = 10, B_BT = 8;
   localparam logic [4:0] OP_LD = 5'd4, OP_ST = 5'd7;
   localparam logic [31:0] RAM_TOP = 32'(`PPC_RAM_TOP);

   typedef enum logic [4:0] {
      S_IDLE  = 5'd0,    /* not active, or never started */
      S_EVAL  = 5'd1,    /* a command or register write was applied: go on */
      S_FETCH = 5'd2,    /* load the descriptor at CommandPtr */
      S_EXEC  = 5'd3,    /* start it */
      S_OSRD  = 5'd4,    /* OUTPUT (ARM): a line of the data ... */
      S_OSWR  = 5'd5,    /* ... into OUT staging */
      S_XFER  = 5'd6,    /* (ARM) waiting for the device to move bytes */
      S_ICRD  = 5'd7,    /* INPUT (ARM): a line of IN staging ... */
      S_ICWR  = 5'd8,    /* ... into memory */
      S_HIN   = 5'd9,    /* INPUT (RTL device): bytes into the line buffer */
      S_HWR   = 5'd10,   /* ... the line buffer to memory */
      S_HOUT  = 5'd11,   /* OUTPUT (RTL device): bytes from the line buffer */
      S_HRD   = 5'd12,   /* ... the next line into it */
      S_DONE  = 5'd13,   /* the command's work is done: its wait condition */
      S_WAITC = 5'd14,   /* waiting for the wait condition to clear */
      S_WB    = 5'd15,   /* write resCount and xferStatus back */
      S_QRD   = 5'd16,   /* LOAD_QUAD from memory */
      S_QWR   = 5'd17,   /* STORE_QUAD to memory */
      S_QDEV  = 5'd18,   /* a quad of a device register: the ARM does it */
      S_FLWB  = 5'd19,   /* FLUSH: write the current resCount and xferStatus back */
      S_DRD   = 5'd20    /* a data command ends: read its descriptor again (TEST) */
   } state_t;

   state_t        r_state, n_state;
   state_t        r_ret, n_ret;         /* the state a command was taken in */
   state_t        r_rs, n_rs;           /* where to go on when the channel is active again */
   logic [15:0]   r_stat, n_stat;       /* ChannelStatus */
   logic [31:0]   r_ptr, n_ptr;         /* CommandPtr */
   logic [31:0]   r_isel, n_isel;
   logic [31:0]   r_bsel, n_bsel;
   logic [31:0]   r_wsel, n_wsel;
   logic          r_have, n_have;       /* the descriptor at r_ptr is fetched and under way */
   logic          r_restart, n_restart; /* RUN or WAKE: fetch afresh */
   logic [15:0]   r_dcmd, n_dcmd;       /* the descriptor */
   logic [15:0]   r_dreq, n_dreq;
   logic [31:0]   r_daddr, n_daddr;
   logic [31:0]   r_ddep, n_ddep;
   logic [31:0]   r_dptr, n_dptr;       /* where it was fetched from (CommandPtr may move: TEST) */
   logic          r_ran, n_ran;         /* a command has been fetched (TEST) */
   logic          r_rr, n_rr;           /* the descriptor was read again at the end */
   logic [15:0]   r_len, n_len;         /* the count left */
   logic [15:0]   r_res, n_res;         /* the resCount last written back */
   logic [31:0]   r_cur, n_cur;         /* (RTL device) the next byte's address */
   logic [16:0]   r_soff, n_soff;       /* staging offset */
   logic [16:0]   r_cnt, n_cnt;         /* (ARM) INPUT bytes moved, not yet copied */
   logic [127:0]  r_lbuf, n_lbuf;
   logic [15:0]   r_lmask, n_lmask;
   logic [31:0]   r_laddr, n_laddr;
   logic [23:0]   r_tseq, n_tseq;       /* the ARM's last command taken */
   logic [23:0]   r_sseq, n_sseq;       /* ... and done */
   logic          r_open, n_open;
   logic          r_f_irq, n_f_irq;
   logic          r_f_newx, n_f_newx;
   logic          r_irq, n_irq;

   /* the condition of a select register: (s & mask) == (value & mask) */
   function automatic logic sel_cond(input logic [31:0] sel, input logic [15:0] st);
      sel_cond = ((st[7:0] & sel[23:16]) == (sel[7:0] & sel[23:16]));
   endfunction
   /* a guest address on the memory port: the ROM (0xff000000 up, its 4MB
    * mirrored) is at ROM_DDR, as kansas_soc.sv maps the CPU's */
   function automatic logic [`PA_WIDTH-1:0] xlate(input logic [31:0] a);
      logic [31:0] t_r;
      t_r = ROM_DDR | {10'd0, a[21:0]};
      xlate = (a[31:24] == 8'hff) ? `PA_WIDTH'(t_r) : `PA_WIDTH'(a);
   endfunction

   wire [3:0] w_cmd = r_dcmd[15:12];
   wire w_data_cmd = r_have & !r_dcmd[15] & !r_dcmd[14];
   wire w_input = r_dcmd[13];
   wire w_quad = (r_dcmd[15:13] == 3'b010);
   wire w_active = r_stat[B_ACTIVE];
   /* the quad's size and aligned address (reqCount[2:0]) */
   wire [2:0] w_qsz = r_dreq[2] ? 3'd4 : r_dreq[1] ? 3'd2 : 3'd1;
   wire [31:0] w_qaddr = r_dreq[2] ? {r_daddr[31:2], 2'd0} : r_dreq[1] ? {r_daddr[31:1], 1'b0} : r_daddr;
   wire [15:0] w_qmask = r_dreq[2] ? 16'h000f : r_dreq[1] ? 16'h0003 : 16'h0001;
   wire w_qram = (w_qaddr < RAM_TOP);

   /* what is taken this cycle: a register write, or the ARM's next command */
   wire w_blocked = (r_state == S_IDLE) | (r_state == S_XFER) | (r_state == S_WAITC) | (r_state == S_QDEV) |
	((r_state == S_HIN) & (r_lmask == 16'd0)) | (r_state == S_HOUT);
   wire w_take_reg = w_blocked & reg_valid;
   wire w_take_cmd = w_blocked & !reg_valid & (cmd[31:8] != r_tseq);
   wire w_take = w_take_reg | w_take_cmd;
   wire [7:0] w_op = w_take_reg ? reg_op : cmd[7:0];
   wire [31:0] w_data = w_take_reg ? reg_data : cmd_data;

   /* the RTL device's streams */
   assign in_ready = (r_state == S_HIN) & (r_len != 16'd0) & !w_take;
   assign out_valid = (r_state == S_HOUT) & r_lmask[r_cur[3:0]] & !w_take;
   assign out_byte = r_lbuf[{r_cur[3:0], 3'd0} +: 8];
   assign in_want = (r_state == S_HIN) & (r_len != 16'd0);
   assign out_want = ((r_state == S_HOUT) | (r_state == S_HRD)) & (r_len != 16'd0);
   /* (a quad of a device register is work under way: the ARM finishes it) */
   assign quiet = (r_state == S_IDLE) | (r_state == S_XFER) | (r_state == S_WAITC) |
		  ((r_state == S_HIN) & (r_lmask == 16'd0)) | ((r_state == S_HOUT) & (r_lmask != 16'd0));
   assign reg_done = w_take_reg;
   assign irq = r_irq;

   /* the ARM's view */
   wire w_qdev = (r_state == S_QDEV);
   assign stat0 = {r_sseq, 1'b0, w_data_cmd, r_f_newx, r_f_irq,
		   w_qdev & (w_cmd == 4'd5), w_qdev & (w_cmd == 4'd4),
		   (r_state == S_XFER) & !w_input, (r_state == S_XFER) & w_input};
   assign stat1 = w_qdev ? {29'd0, w_qsz} : {12'd0, r_daddr[3:0], r_len};
   assign stat2 = {r_stat, 16'd0};
   assign stat3 = r_ptr;
   assign stat4 = w_qaddr;
   assign stat5 = r_ddep;

   /* staging: the end of an OUTPUT's lines, and a line's INPUT bytes */
   wire [16:0] w_send = {13'd0, r_daddr[3:0]} + {1'b0, r_dreq};
   wire [4:0] w_room = 5'd16 - {1'b0, r_soff[3:0]};
   wire [4:0] w_k = (r_cnt < {12'd0, w_room}) ? r_cnt[4:0] : w_room;
   wire [15:0] w_kmask = 16'(((17'd1 << w_k) - 17'd1) << r_soff[3:0]);
   wire [31:0] w_dline = {r_daddr[31:4], 4'd0};
   wire [31:0] w_osrc = w_dline + {15'd0, r_soff};                  /* OUTPUT: the line to stage */
   wire [31:0] w_osa = OUT_PA + {15'd0, r_soff};                     /* ... and its staging line */
   wire [31:0] w_isa = IN_PA + {15'd0, r_soff[16:4], 4'd0};          /* INPUT: the staging line */
   wire [31:0] w_ima = w_dline + {15'd0, r_soff[16:4], 4'd0};        /* ... and its memory line */
   /* stores go to RAM only: a descriptor or buffer in the ROM is not written */
   wire w_dram = (r_dptr < RAM_TOP);
   wire w_iram = (w_ima < RAM_TOP);
   wire w_hram = (r_laddr < RAM_TOP);
   wire w_wdone = mem_rsp_valid | ((r_state == S_WB) & !w_dram) | ((r_state == S_FLWB) & !w_dram) |
	((r_state == S_ICWR) & !w_iram) | ((r_state == S_HWR) & !w_hram);
   /* (RTL device) OUTPUT: the bytes of the line at r_cur still to send */
   wire [4:0] w_hroom = 5'd16 - {1'b0, r_cur[3:0]};
   wire [4:0] w_hk = (r_len < {11'd0, w_hroom}) ? r_len[4:0] : w_hroom;
   wire [15:0] w_hmask = 16'(((17'd1 << w_hk) - 17'd1) << r_cur[3:0]);

   always_comb
     begin
	mem_req_valid = 1'b0;
	mem_req_addr = xlate(r_ptr);
	mem_req_opcode = OP_LD;
	mem_req_store_data = r_lbuf;
	mem_req_mask = 16'hffff;
	case(r_state)
	  S_FETCH:
	    begin
	       mem_req_valid = 1'b1;
	    end
	  S_DRD:
	    begin
	       mem_req_valid = 1'b1;
	       mem_req_addr = xlate(r_dptr);
	    end
	  S_FLWB:
	    begin
	       mem_req_valid = w_dram;
	       mem_req_addr = `PA_WIDTH'(r_dptr);
	       mem_req_opcode = OP_ST;
	       mem_req_store_data = {(r_stat | 16'h2000), r_len, 96'd0};
	       mem_req_mask = 16'hf000;
	    end
	  S_WB:
	    begin
	       mem_req_valid = w_dram;
	       mem_req_addr = `PA_WIDTH'(r_dptr);
	       mem_req_opcode = OP_ST;
	       mem_req_store_data = {r_stat, r_len, r_ddep, 64'd0};
	       mem_req_mask = (w_cmd == 4'd5) ? 16'hff00 : (w_cmd == 4'd6) ? 16'hc000 : 16'hf000;
	    end
	  S_OSRD:
	    begin
	       mem_req_valid = 1'b1;
	       mem_req_addr = xlate(w_osrc);
	    end
	  S_OSWR:
	    begin
	       mem_req_valid = 1'b1;
	       mem_req_addr = `PA_WIDTH'(w_osa);
	       mem_req_opcode = OP_ST;
	    end
	  S_ICRD:
	    begin
	       mem_req_valid = 1'b1;
	       mem_req_addr = `PA_WIDTH'(w_isa);
	    end
	  S_ICWR:
	    begin
	       mem_req_valid = w_iram;
	       mem_req_addr = `PA_WIDTH'(w_ima);
	       mem_req_opcode = OP_ST;
	       mem_req_mask = w_kmask;
	    end
	  S_HWR:
	    begin
	       mem_req_valid = w_hram;
	       mem_req_addr = `PA_WIDTH'({r_laddr[31:4], 4'd0});
	       mem_req_opcode = OP_ST;
	       mem_req_mask = r_lmask;
	    end
	  S_HRD:
	    begin
	       mem_req_valid = 1'b1;
	       mem_req_addr = xlate({r_cur[31:4], 4'd0});
	    end
	  S_QRD:
	    begin
	       mem_req_valid = 1'b1;
	       mem_req_addr = `PA_WIDTH'({w_qaddr[31:4], 4'd0});
	    end
	  S_QWR:
	    begin
	       mem_req_valid = 1'b1;
	       mem_req_addr = `PA_WIDTH'({w_qaddr[31:4], 4'd0});
	       mem_req_opcode = OP_ST;
	       mem_req_store_data = {96'd0, r_ddep} << {w_qaddr[3:0], 3'd0};
	       mem_req_mask = w_qmask << w_qaddr[3:0];
	    end
	  default:
	    begin
	    end
	endcase // case (r_state)
     end // always_comb

   logic [15:0] t_m, t_v;
   logic        t_cond;
   logic        t_flush;
   logic [127:0] t_q;

   always_comb
     begin
	n_state = r_state;
	n_ret = r_ret;
	n_rs = r_rs;
	n_stat = r_stat;
	n_ptr = r_ptr;
	n_isel = r_isel;
	n_bsel = r_bsel;
	n_wsel = r_wsel;
	n_have = r_have;
	n_restart = r_restart;
	n_dcmd = r_dcmd;
	n_dreq = r_dreq;
	n_daddr = r_daddr;
	n_ddep = r_ddep;
	n_dptr = r_dptr;
	n_ran = r_ran;
	n_rr = r_rr;
	n_len = r_len;
	n_res = r_res;
	n_cur = r_cur;
	n_soff = r_soff;
	n_cnt = r_cnt;
	n_lbuf = r_lbuf;
	n_lmask = r_lmask;
	n_laddr = r_laddr;
	n_tseq = r_tseq;
	n_sseq = r_sseq;
	n_open = r_open;
	n_f_irq = r_f_irq;
	n_f_newx = r_f_newx;
	n_irq = 1'b0;
	t_m = w_data[31:16];
	t_v = w_data[15:0];
	t_cond = 1'b0;
	t_q = mem_rsp_load_data >> {w_qaddr[3:0], 3'd0};
	t_flush = 1'b0;

	/* the ARM's command is done once the engine blocks again */
	if(w_blocked & !w_take & r_open)
	  begin
	     n_open = 1'b0;
	     n_sseq = r_tseq;
	  end

	case(r_state)
	  S_EVAL:
	    begin
	       if(!w_active)
		 begin
		    n_state = S_IDLE;
		    n_rs = (r_ret == S_IDLE) ? r_rs : r_ret;
		 end
	       else if(r_restart)
		 begin
		    n_restart = 1'b0;
		    n_have = 1'b0;
		    n_state = S_FETCH;
		 end
	       else if(!r_have)
		 begin
		    /* active with nothing under way (a PAUSE cleared at a STOP) */
		    n_state = S_IDLE;
		 end
	       else
		 begin
		    n_state = (r_ret == S_IDLE) ? r_rs : r_ret;
		    if((n_state == S_XFER) & w_input & (r_cnt != 17'd0))
		      begin
			 n_state = S_ICRD;
		      end
		    else if(n_state == S_IDLE)
		      begin
			 n_state = S_FETCH;
		      end
		 end
	    end
	  S_FLWB:
	    begin
	       if(w_wdone)
		 begin
		    n_state = S_EVAL;
		 end
	    end
	  S_FETCH:
	    begin
	       if(mem_rsp_valid)
		 begin
		    n_dreq = mem_rsp_load_data[15:0];
		    n_dcmd = mem_rsp_load_data[31:16];
		    n_rr = 1'b0;
		    n_daddr = mem_rsp_load_data[63:32];
		    n_ddep = mem_rsp_load_data[95:64];
		    n_dptr = r_ptr;
		    n_ran = 1'b1;
		    n_stat[B_WAKE] = 1'b0;
		    n_stat[B_BT] = 1'b0;
		    n_have = 1'b1;
		    n_state = S_EXEC;
		 end
	    end
	  S_EXEC:
	    begin
	       n_len = 16'd0;
	       n_soff = 17'd0;
	       n_cnt = 17'd0;
	       n_lmask = 16'd0;
	       n_cur = r_daddr;
	       if(!r_dcmd[15] & (!r_dcmd[14] | !r_dcmd[13]))
		 begin
		    if(!r_dcmd[14])
		      begin
			 /* INPUT / OUTPUT */
			 n_len = r_dreq;
			 n_f_newx = 1'b1;
			 if(r_dreq == 16'd0)
			   begin
			      n_state = S_DONE;
			   end
			 else if(dev_hw)
			   begin
			      n_state = w_input ? S_HIN : S_HOUT;
			   end
			 else if(w_input)
			   begin
			      n_soff = {13'd0, r_daddr[3:0]};
			      n_state = S_XFER;
			   end
			 else
			   begin
			      n_state = S_OSRD;
			   end
		      end
		    else
		      begin
			 /* STORE_QUAD / LOAD_QUAD: resCount is written as reqCount */
			 n_len = r_dreq;
			 n_state = !w_qram ? S_QDEV : r_dcmd[12] ? S_QRD : S_QWR;
		      end
		 end
	       else if(w_cmd == 4'd6)
		 begin
		    n_state = S_DONE;
		 end
	       else if(w_cmd == 4'd7)
		 begin
		    /* STOP: CommandPtr stays on it */
		    n_stat[B_ACTIVE] = 1'b0;
		    n_have = 1'b0;
		    n_rs = S_IDLE;
		    n_state = S_IDLE;
		 end
	       else
		 begin
		    n_stat[B_DEAD] = 1'b1;
		    n_stat[B_ACTIVE] = 1'b0;
		    n_have = 1'b0;
		    n_rs = S_IDLE;
		    n_state = S_IDLE;   /* (no interrupt: TEST) */
		 end
	    end
	  S_OSRD:
	    begin
	       if(mem_rsp_valid)
		 begin
		    n_lbuf = mem_rsp_load_data;
		    n_state = S_OSWR;
		 end
	    end
	  S_OSWR:
	    begin
	       if(mem_rsp_valid)
		 begin
		    n_soff = r_soff + 17'd16;
		    if((r_soff + 17'd16) >= w_send)
		      begin
			 n_soff = {13'd0, r_daddr[3:0]};
			 n_state = S_XFER;
		      end
		    else
		      begin
			 n_state = S_OSRD;
		      end
		 end
	    end
	  S_ICRD:
	    begin
	       if(mem_rsp_valid)
		 begin
		    n_lbuf = mem_rsp_load_data;
		    n_state = S_ICWR;
		 end
	    end
	  S_ICWR:
	    begin
	       if(w_wdone)
		 begin
		    n_soff = r_soff + {12'd0, w_k};
		    n_cnt = r_cnt - {12'd0, w_k};
		    n_len = r_len - {11'd0, w_k};
		    n_state = (r_cnt != {12'd0, w_k}) ? S_ICRD : (r_len == {11'd0, w_k}) ? S_DONE : S_XFER;
		 end
	    end
	  S_HIN:
	    begin
	       if(in_ready & in_valid)
		 begin
		    n_lbuf[{r_cur[3:0], 3'd0} +: 8] = in_byte;
		    n_lmask[r_cur[3:0]] = 1'b1;
		    n_laddr = (r_lmask == 16'd0) ? r_cur : r_laddr;
		    n_cur = r_cur + 32'd1;
		    n_len = r_len - 16'd1;
		    if((r_cur[3:0] == 4'hf) | (r_len == 16'd1))
		      begin
			 n_state = S_HWR;
		      end
		 end
	       else if((r_lmask != 16'd0) & !in_valid)
		 begin
		    n_state = S_HWR;
		 end
	    end
	  S_HWR:
	    begin
	       if(w_wdone)
		 begin
		    n_lmask = 16'd0;
		    n_state = (r_len == 16'd0) ? S_DONE : S_HIN;
		 end
	    end
	  S_HOUT:
	    begin
	       if(out_valid & out_ready)
		 begin
		    n_lmask[r_cur[3:0]] = 1'b0;
		    n_cur = r_cur + 32'd1;
		    n_len = r_len - 16'd1;
		    if(r_len == 16'd1)
		      begin
			 n_lmask = 16'd0;
			 n_state = S_DONE;
		      end
		 end
	       else if(!w_take & (r_lmask == 16'd0))
		 begin
		    n_state = S_HRD;
		 end
	    end
	  S_HRD:
	    begin
	       if(mem_rsp_valid)
		 begin
		    n_lbuf = mem_rsp_load_data;
		    n_lmask = w_hmask;
		    n_state = S_HOUT;
		 end
	    end
	  S_QRD:
	    begin
	       if(mem_rsp_valid)
		 begin
		    n_ddep = (w_qsz == 3'd4) ? t_q[31:0] : (w_qsz == 3'd2) ? {16'd0, t_q[15:0]} : {24'd0, t_q[7:0]};
		    n_state = S_DONE;
		 end
	    end
	  S_QWR:
	    begin
	       if(mem_rsp_valid)
		 begin
		    n_state = S_DONE;
		 end
	    end
	  S_DRD:
	    begin
	       /* the reference model takes a data command's i, b and w bits and its
		* cmdDep from the descriptor as it is in memory when the transfer ends,
		* so a descriptor rewritten under way decides with its new bits (TEST;
		* MAME dbdma.cpp keeps the copy it fetched) */
	       if(mem_rsp_valid)
		 begin
		    n_dcmd[5:0] = mem_rsp_load_data[21:16];
		    n_ddep = mem_rsp_load_data[95:64];
		    n_rr = 1'b1;
		    n_state = S_DONE;
		 end
	    end
	  S_DONE:
	    begin
	       /* w: 0 never, 1 if the condition holds, 2 if not, 3 always */
	       t_cond = sel_cond(r_wsel, r_stat);
	       if(!r_rr & (w_cmd < 4'd4))
		 begin
		    n_state = S_DRD;
		 end
	       else if((r_dcmd[1:0] == 2'd3) | ((r_dcmd[1:0] == 2'd1) & t_cond) | ((r_dcmd[1:0] == 2'd2) & !t_cond))
		 begin
		    n_state = S_WAITC;
		    /* the next look reads the descriptor again too (TEST); not in the
		     * RTL-device mode, which looks every cycle */
		    n_rr = dev_hw;
		 end
	       else
		 begin
		    /* b: the branch (not for the quads); xferStatus shows its BT */
		    t_cond = sel_cond(r_bsel, r_stat);
		    n_stat[B_BT] = !w_quad & ((r_dcmd[3:2] == 2'd3) | ((r_dcmd[3:2] == 2'd1) & t_cond) |
					      ((r_dcmd[3:2] == 2'd2) & !t_cond));
		    n_state = S_WB;
		 end
	    end
	  S_WAITC:
	    begin
	       /* the RTL device's status bits change by themselves: look again */
	       if(dev_hw & !w_take)
		 begin
		    n_state = S_DONE;
		 end
	    end
	  S_WB:
	    begin
	       if(w_wdone)
		 begin
		    n_res = r_len;
		    n_have = 1'b0;
		    /* i: the interrupt */
		    t_cond = sel_cond(r_isel, r_stat);
		    if((r_dcmd[5:4] == 2'd3) | ((r_dcmd[5:4] == 2'd1) & t_cond) | ((r_dcmd[5:4] == 2'd2) & !t_cond))
		      begin
			 n_irq = 1'b1;
			 n_f_irq = 1'b1;
		      end
		    /* the branch was decided before the write-back (BT) */
		    n_ptr = r_stat[B_BT] ? {r_ddep[31:4], 4'd0} : (r_ptr + 32'd16);
		    n_state = S_FETCH;
		 end
	    end
	  default:
	    begin
	    end
	endcase // case (r_state)

	/* a command or register write, in a blocked state */
	if(w_take)
	  begin
	     n_ret = r_state;
	     n_state = S_EVAL;
	     if(w_take_cmd)
	       begin
		  n_tseq = cmd[31:8];
		  n_open = 1'b1;
		  n_f_irq = 1'b0;
		  n_f_newx = 1'b0;
	       end
	     case(w_op)
	       8'h00:
		 begin
		    /* ChannelControl: the mask is in the upper half.  A write of s7-s0,
		     * or one that makes the channel active, has a waiting command look at
		     * its condition again (as the device's next try does; op 40 does
		     * not: TEST) */
		    n_ret = ((r_state == S_WAITC) & (t_m[7:0] != 8'd0)) ? S_DONE : r_state;
		    n_stat[7:0] = (r_stat[7:0] & ~t_m[7:0]) | (t_v[7:0] & t_m[7:0]);
		    if(t_m[B_RUN] & t_v[B_RUN])
		      begin
			 n_stat[B_RUN] = 1'b1;
			 /* (set while PAUSE is, it starts nothing: TEST) */
			 n_restart = r_restart | (!r_stat[B_RUN] & !(t_m[B_PAUSE] ? t_v[B_PAUSE] : r_stat[B_PAUSE]));
		      end
		    else if(t_m[B_RUN])
		      begin
			 /* a stop ends the current command with its interrupt (TEST) */
			 t_cond = sel_cond(r_isel, r_stat);
			 if(r_have & r_stat[B_ACTIVE] & ((r_dcmd[5:4] == 2'd3) | ((r_dcmd[5:4] == 2'd1) & t_cond) |
						       ((r_dcmd[5:4] == 2'd2) & !t_cond)))
			   begin
			      n_irq = 1'b1;
			      n_f_irq = 1'b1;
			   end
			 n_stat[B_RUN] = 1'b0;
			 n_stat[B_DEAD] = 1'b0;
		      end
		    /* FLUSH: an active INPUT writes its resCount and xferStatus (with
		     * FLUSH) back; the bit is clear again by the time anyone looks (TEST) */
		    if(t_m[B_FLUSH] & t_v[B_FLUSH] & w_data_cmd & w_input & r_stat[B_ACTIVE])
		      begin
			 t_flush = 1'b1;
		      end
		    /* WAKE: a channel stopped at a STOP fetches it again */
		    if(t_m[B_WAKE] & t_v[B_WAKE] & r_stat[B_RUN] & !r_have)
		      begin
			 n_restart = 1'b1;
		      end
		    /* (a stop of a channel that has fetched a command leaves PAUSE as it is: TEST) */
		    if(t_m[B_PAUSE] & !(t_m[B_RUN] & !t_v[B_RUN] & r_ran))
		      begin
			 n_stat[B_PAUSE] = t_v[B_PAUSE];
		      end
		    if(n_stat[B_PAUSE] | n_stat[B_DEAD])
		      begin
			 n_stat[B_ACTIVE] = 1'b0;
		      end
		    else if(t_m[B_RUN] & !t_v[B_RUN])
		      begin
			 n_stat[B_ACTIVE] = 1'b0;
		      end
		    else if(t_m[B_PAUSE])
		      begin
			 /* clearing PAUSE goes on even with RUN clear (TEST) */
			 n_stat[B_ACTIVE] = 1'b1;
			 n_ret = ((r_state == S_IDLE) & !r_stat[B_ACTIVE] & (r_rs == S_WAITC)) ? S_DONE : n_ret;
		      end
		    else if(n_stat[B_RUN] & (t_m[B_RUN] | (t_m[B_WAKE] & t_v[B_WAKE])))
		      begin
			 n_stat[B_ACTIVE] = 1'b1;
		      end
		 end
	       8'h0c:
		 begin
		    if(!r_stat[B_ACTIVE])
		      begin
			 n_ptr = {w_data[31:4], 4'd0};
			 /* the next activation starts here (MAME dbdma.cpp cmdpointer_w
			  * fetches at once), unless a command is under way (TEST) */
			 n_restart = !r_have;
		      end
		 end
	       8'h10:
		 begin
		    n_isel = w_data & 32'h00ff00ff;
		 end
	       8'h14:
		 begin
		    n_bsel = w_data & 32'h00ff00ff;
		 end
	       8'h18:
		 begin
		    n_wsel = w_data & 32'h00ff00ff;
		 end
	       8'h40:
		 begin
		    n_stat = (r_stat & ~t_m) | (t_v & t_m);
		    n_stat[B_FLUSH] = 1'b0;
		 end
	       8'h44:
		 begin
		    /* (the ARM) the wait condition is looked at again only when the
		     * device has tried again (TEST) */
		    if(r_state == S_WAITC)
		      begin
			 n_ret = S_DONE;
		      end
		    if(r_state == S_XFER)
		      begin
			 if(w_input)
			   begin
			      n_cnt = r_cnt + w_data[16:0];
			   end
			 else
			   begin
			      n_len = r_len - w_data[15:0];
			      n_ret = (r_len == w_data[15:0]) ? S_DONE : S_XFER;
			   end
		      end
		 end
	       8'h48:
		 begin
		    if(r_state == S_QDEV)
		      begin
			 n_ret = S_DONE;
			 if(w_cmd == 4'd5)
			   begin
			      /* the ARM's value as it is (TEST, size 4; 1 and 2 untested) */
			      n_ddep = (w_qsz == 3'd4) ? w_data : (w_qsz == 3'd2) ? {16'd0, w_data[15:0]} : {24'd0, w_data[7:0]};
			   end
		      end
		 end
	       default:
		 begin
		 end
	     endcase // case (w_op)
	     if(t_flush)
	       begin
		  n_state = S_FLWB;
	       end
	  end // if (w_take)

	/* the RTL device's DREQ is status bit 5 */
	if(dev_hw)
	  begin
	     n_stat[5] = dev_drq;
	  end
     end // always_comb

   always_ff @(posedge clk)
     begin
	if(reset)
	  begin
	     r_state <= S_IDLE;
	     r_ret <= S_IDLE;
	     r_rs <= S_IDLE;
	     r_stat <= 16'd0;
	     r_ptr <= 32'd0;
	     r_isel <= 32'd0;
	     r_bsel <= 32'd0;
	     r_wsel <= 32'd0;
	     r_have <= 1'b0;
	     r_restart <= 1'b0;
	     r_dcmd <= 16'd0;
	     r_dreq <= 16'd0;
	     r_daddr <= 32'd0;
	     r_ddep <= 32'd0;
	     r_dptr <= 32'd0;
	     r_ran <= 1'b0;
	     r_rr <= 1'b0;
	     r_len <= 16'd0;
	     r_res <= 16'd0;
	     r_cur <= 32'd0;
	     r_soff <= 17'd0;
	     r_cnt <= 17'd0;
	     r_lbuf <= 128'd0;
	     r_lmask <= 16'd0;
	     r_laddr <= 32'd0;
	     r_tseq <= 24'd0;
	     r_sseq <= 24'd0;
	     r_open <= 1'b0;
	     r_f_irq <= 1'b0;
	     r_f_newx <= 1'b0;
	     r_irq <= 1'b0;
	  end
	else
	  begin
	     r_state <= n_state;
	     r_ret <= n_ret;
	     r_rs <= n_rs;
	     r_stat <= n_stat;
	     r_ptr <= n_ptr;
	     r_isel <= n_isel;
	     r_bsel <= n_bsel;
	     r_wsel <= n_wsel;
	     r_have <= n_have;
	     r_restart <= n_restart;
	     r_dcmd <= n_dcmd;
	     r_dreq <= n_dreq;
	     r_daddr <= n_daddr;
	     r_ddep <= n_ddep;
	     r_dptr <= n_dptr;
	     r_ran <= n_ran;
	     r_rr <= n_rr;
	     r_len <= n_len;
	     r_res <= n_res;
	     r_cur <= n_cur;
	     r_soff <= n_soff;
	     r_cnt <= n_cnt;
	     r_lbuf <= n_lbuf;
	     r_lmask <= n_lmask;
	     r_laddr <= n_laddr;
	     r_tseq <= n_tseq;
	     r_sseq <= n_sseq;
	     r_open <= n_open;
	     r_f_irq <= n_f_irq;
	     r_f_newx <= n_f_newx;
	     r_irq <= n_irq;
	  end
     end // always_ff

endmodule // dbdma_engine

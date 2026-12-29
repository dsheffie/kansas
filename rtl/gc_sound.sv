// -----------------------------------------------------------------------------
// gc_sound.sv -- Grand Central's sound output: the AWACS codec's registers, the
// sound-out DBDMA channel (channel 8, dbdma_engine.sv), and a sink that takes
// the channel's bytes at the selected sample rate into a capture ring in DDR
// for the ARM (kansas_arm --snd-wav / --snd-pipe, top.cc).
//
// Written from the AWACS register layout and bit fields in Linux
// sound/ppc/awacs.h (facts only: control, codec control, codec status, clip
// count, byte swap; the rate field and its 44.1 kHz family), the instantiating
// code (curio_regs.sv, curio_scsi.sv, kansas_soc.sv) and the ARM's reader
// (arm/kansas_arm.cc); behavior cross-referenced with powermac-sim's Mac board
// model by black-box tests (PROVENANCE.md).
//
// Parts of the behaviour follow MAME, used under its BSD-3-Clause license
// (mamedev/mame commit 48971e985f2864b47188130b35f3363df959f678):
//   src/mame/apple/awacs_macrisc.cpp: the rate code's divisors of 22.5792 MHz
//   (512 .. 3072 = 44100 .. 7350 Hz), the codec status fields (ready bit 22,
//   revision [15:12], manufacturer [11:8]) and control reading back as written.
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
// AWACS (a word every 16 bytes, aw_reg 0-5; values as the guest's
// little-endian word):
//   0 control: kept; [10:8] the sample rate (0 44100 .. 7 7350 Hz)
//   1 codec control: kept; the codec takes a command at once, so NEWECMD
//     (bit 24) reads 0
//   2 codec status: 0x00403100 (valid, revision 3, manufacturer 1)
//   3 clip count: 0 (nothing clips)
//   4 byte swap: [0] the samples are little-endian (swapped into the capture)
//   5 kept
// The sink takes a stereo 16-bit frame (4 bytes) per sample period and writes
// the ring a 16-byte line at a time: CAP_PA + (bytes written mod 2^CAP_LG).
// status = {bytes written[31:4], the rate code, a register quad was asked for
// (the channel has no ARM to do one: it waits for ever)}.
// -----------------------------------------------------------------------------
`include "soc.vh"
module gc_sound #(parameter logic [31:0] ROM_DDR = 32'h10000000,
		  parameter logic [31:0] CAP_PA  = 32'h1d000000,
		  parameter int          CAP_LG  = 24,
		  parameter logic [31:0] CLK_HZ  = 32'(`KANSAS_CLK_MHZ * 1000000))
  (input  logic                 clk,
   input  logic                 reset,
   /* AWACS: done in the cycle */
   input  logic                 aw_valid,
   input  logic                 aw_store,
   input  logic [2:0]           aw_reg,
   input  logic [31:0]          aw_wdata,
   output logic [31:0]          aw_rdata,
   /* channel 8's registers (curio_regs.sv) */
   input  logic                 reg_valid,
   input  logic [7:0]           reg_op,
   input  logic [31:0]          reg_data,
   output logic                 reg_done,
   output logic [15:0]          ch_stat,
   output logic [31:0]          ch_ptr,
   output logic                 irq,        // a pulse
   output logic [31:0]          status,
   /* memory: held until mem_rsp_valid */
   output logic                 mem_req_valid,
   output logic [`PA_WIDTH-1:0] mem_req_addr,
   output logic [4:0]           mem_req_opcode,
   output logic [127:0]         mem_req_store_data,
   output logic [15:0]          mem_req_mask,
   input  logic                 mem_rsp_valid,
   input  logic [127:0]         mem_rsp_load_data);

   localparam logic [31:0] CODEC_STATUS = 32'h00403100;   /* (TEST) */

   /* ---- AWACS's registers ---- */
   logic [31:0] r_ctl, n_ctl;
   logic [31:0] r_codec, n_codec;
   logic        r_swap, n_swap;
   logic [31:0] r_r5, n_r5;

   always_comb
     begin
	aw_rdata = 32'd0;
	case(aw_reg)
	  3'd0:
	    begin
	       aw_rdata = r_ctl;
	    end
	  3'd1:
	    begin
	       aw_rdata = {r_codec[31:25], 1'b0, r_codec[23:0]};
	    end
	  3'd2:
	    begin
	       aw_rdata = CODEC_STATUS;
	    end
	  3'd4:
	    begin
	       aw_rdata = {31'd0, r_swap};
	    end
	  3'd5:
	    begin
	       aw_rdata = r_r5;
	    end
	  default:
	    begin
	    end
	endcase // case (aw_reg)
     end // always_comb

   always_comb
     begin
	n_ctl = r_ctl;
	n_codec = r_codec;
	n_swap = r_swap;
	n_r5 = r_r5;
	if(aw_valid & aw_store)
	  begin
	     case(aw_reg)
	       3'd0:
		 begin
		    n_ctl = aw_wdata;
		 end
	       3'd1:
		 begin
		    n_codec = aw_wdata;
		 end
	       3'd4:
		 begin
		    n_swap = aw_wdata[0];
		 end
	       3'd5:
		 begin
		    n_r5 = aw_wdata;
		 end
	       default:
		 begin
		 end
	     endcase // case (aw_reg)
	  end
     end // always_comb

   /* ---- the channel ---- */
   wire w_e_valid, w_e_rsp, w_out_valid, w_out_ready;
   wire [`PA_WIDTH-1:0] w_e_addr;
   wire [4:0] w_e_opcode;
   wire [127:0] w_e_data;
   wire [15:0] w_e_mask;
   wire [7:0] w_out_byte;
   wire [31:0] w_stat0, w_stat2;

   dbdma_engine #(.ROM_DDR(ROM_DDR)) u_dma
     (
      .clk(clk),
      .reset(reset),
      .cmd_data(32'd0),
      .cmd(32'd0),
      .stat0(w_stat0),
      .stat1(),
      .stat2(w_stat2),
      .stat3(ch_ptr),
      .stat4(),
      .stat5(),
      .irq(irq),
      .dev_hw(1'b1),
      .reg_valid(reg_valid),
      .reg_op(reg_op),
      .reg_data(reg_data),
      .reg_done(reg_done),
      .dev_drq(1'b0),
      .in_valid(1'b0),
      .in_byte(8'd0),
      .in_ready(),
      .out_ready(w_out_ready),
      .out_valid(w_out_valid),
      .out_byte(w_out_byte),
      .in_want(),
      .out_want(),
      .quiet(),
      .mem_req_valid(w_e_valid),
      .mem_req_addr(w_e_addr),
      .mem_req_opcode(w_e_opcode),
      .mem_req_store_data(w_e_data),
      .mem_req_mask(w_e_mask),
      .mem_rsp_valid(w_e_rsp),
      .mem_rsp_load_data(mem_rsp_load_data)
      );
   assign ch_stat = w_stat2[31:16];

   /* ---- the sink: a frame of credit per sample period ---- */
   wire [2:0] w_rate = r_ctl[10:8];
   wire [31:0] w_hz = (w_rate == 3'd0) ? 32'd44100 : (w_rate == 3'd1) ? 32'd29400 :
	       (w_rate == 3'd2) ? 32'd22050 : (w_rate == 3'd3) ? 32'd17640 :
	       (w_rate == 3'd4) ? 32'd14700 : (w_rate == 3'd5) ? 32'd11025 :
	       (w_rate == 3'd6) ? 32'd8820 : 32'd7350;

   typedef enum logic [1:0] { C_FILL = 2'd0, C_WRITE = 2'd1 } cap_t;
   cap_t         r_cst, n_cst;
   logic [31:0]  r_acc, n_acc;          /* the sample clock: += rate, a frame at CLK_HZ */
   logic [3:0]   r_credit, n_credit;    /* bytes the sink may take */
   logic [127:0] r_cbuf, n_cbuf;
   logic [4:0]   r_cn, n_cn;            /* bytes in r_cbuf */
   logic [31:0]  r_cwr, n_cwr;          /* bytes written to the ring */
   logic         r_quad, n_quad;
   logic         r_m_cap, n_m_cap;      /* the memory port is the capture's */
   logic         r_m_eng, n_m_eng;      /* ... the channel's */
   logic         r_m_gap, n_m_gap;      /* (a cycle between two accesses) */

   assign w_out_ready = (r_cst == C_FILL) & (r_credit != 4'd0) & (r_cn != 5'd16);
   wire w_take = w_out_ready & w_out_valid;
   wire [3:0] w_pos = r_cn[3:0] ^ {3'd0, r_swap};
   wire [CAP_LG-1:0] w_cap_off = r_cwr[CAP_LG-1:0];
   wire [31:0] w_cap_pa = CAP_PA + {{(32-CAP_LG){1'b0}}, w_cap_off};

   always_comb
     begin
	n_cst = r_cst;
	n_acc = r_acc + w_hz;
	n_credit = r_credit;
	n_cbuf = r_cbuf;
	n_cn = r_cn;
	n_cwr = r_cwr;
	n_quad = r_quad | w_stat0[2] | w_stat0[3];
	n_m_cap = r_m_cap;
	n_m_eng = r_m_eng;
	n_m_gap = 1'b0;
	if(r_acc >= CLK_HZ)
	  begin
	     n_acc = r_acc - CLK_HZ + w_hz;
	     /* (at most two frames ahead: no burst after the channel was idle) */
	     n_credit = (r_credit > 4'd4) ? 4'd8 : (r_credit + 4'd4);
	  end
	if(w_take)
	  begin
	     n_cbuf[{w_pos, 3'd0} +: 8] = w_out_byte;
	     n_cn = r_cn + 5'd1;
	     n_credit = n_credit - 4'd1;
	  end
	case(r_cst)
	  C_FILL:
	    begin
	       if(r_cn == 5'd16)
		 begin
		    n_cst = C_WRITE;
		 end
	    end
	  C_WRITE:
	    begin
	       if(r_m_cap & mem_rsp_valid)
		 begin
		    n_cn = 5'd0;
		    n_cwr = r_cwr + 32'd16;
		    n_cst = C_FILL;
		 end
	    end
	  default:
	    begin
	    end
	endcase // case (r_cst)

	/* the memory port: one access at a time, held until its response */
	if((r_m_cap | r_m_eng) & mem_rsp_valid)
	  begin
	     n_m_cap = 1'b0;
	     n_m_eng = 1'b0;
	     n_m_gap = 1'b1;
	  end
	else if(!r_m_cap & !r_m_eng & !r_m_gap)
	  begin
	     n_m_cap = (r_cst == C_WRITE);
	     n_m_eng = (r_cst != C_WRITE) & w_e_valid;
	  end
     end // always_comb

   assign w_e_rsp = r_m_eng & mem_rsp_valid;
   assign mem_req_valid = r_m_cap | r_m_eng;
   assign mem_req_addr = r_m_cap ? `PA_WIDTH'(w_cap_pa) : w_e_addr;
   assign mem_req_opcode = r_m_cap ? 5'd7 : w_e_opcode;
   assign mem_req_store_data = r_m_cap ? r_cbuf : w_e_data;
   assign mem_req_mask = r_m_cap ? 16'hffff : w_e_mask;
   assign status = {r_cwr[31:4], w_rate, r_quad};

   always_ff @(posedge clk)
     begin
	if(reset)
	  begin
	     r_ctl <= 32'd0;
	     r_codec <= 32'd0;
	     r_swap <= 1'b0;
	     r_r5 <= 32'd0;
	     r_cst <= C_FILL;
	     r_acc <= 32'd0;
	     r_credit <= 4'd0;
	     r_cbuf <= 128'd0;
	     r_cn <= 5'd0;
	     r_cwr <= 32'd0;
	     r_quad <= 1'b0;
	     r_m_cap <= 1'b0;
	     r_m_eng <= 1'b0;
	     r_m_gap <= 1'b0;
	  end
	else
	  begin
	     r_ctl <= n_ctl;
	     r_codec <= n_codec;
	     r_swap <= n_swap;
	     r_r5 <= n_r5;
	     r_cst <= n_cst;
	     r_acc <= n_acc;
	     r_credit <= n_credit;
	     r_cbuf <= n_cbuf;
	     r_cn <= n_cn;
	     r_cwr <= n_cwr;
	     r_quad <= n_quad;
	     r_m_cap <= n_m_cap;
	     r_m_eng <= n_m_eng;
	     r_m_gap <= n_m_gap;
	  end
     end // always_ff

endmodule // gc_sound

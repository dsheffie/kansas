// -----------------------------------------------------------------------------
// gc_sound.sv -- Grand Central's sound out in RTL (DBDMA_RTL_PLAN.md 3a): AWACS's
// registers (as somerset mac_board.cc awacs_ld / awacs_st, DingusPPC's
// Screamer), its DBDMA channel (8, dbdma_engine.sv with dev_hw) and a sink.
//
// The sink takes one frame (4 bytes, 16-bit stereo) per sample period at the
// rate the sound-control register selects, as a codec would, and drops it.
// Every byte it takes is also written to the capture ring (CAP_PA, 1 << CAP_LG
// bytes, wrapping), for the ARM to save as a .wav.  status = {bytes written
// [31:4], the rate code [2:0], a register quad was asked for}.
//
// The register path is curio_regs.sv's (the same queue, op bit 5):
//   aw_*: an AWACS register access, done in the cycle; a load's value is
//         aw_rdata (for aw_reg), and a load of the clip register clears it
//   reg_*: the channel's register writes, as dbdma_engine's
// Values are as the window carries them: the CPU's big-endian word with its
// bytes swapped (bswap32 of what the ISS's awacs_st gets / awacs_ld returns).
// -----------------------------------------------------------------------------
`include "machine.vh"
module gc_sound #(parameter logic [31:0] ROM_DDR = 32'h10000000,
		  parameter logic [31:0] CAP_PA  = 32'h1d000000,
		  parameter int          CAP_LG  = 24,
		  parameter logic [31:0] CLK_HZ  = 32'(`KANSAS_CLK_MHZ * 1000000))
  (input  logic                 clk,
   input  logic                 reset,
   /* AWACS's registers */
   input  logic                 aw_valid,
   input  logic                 aw_store,
   input  logic [2:0]           aw_reg,
   input  logic [31:0]          aw_wdata,
   output logic [31:0]          aw_rdata,
   /* the channel's */
   input  logic                 reg_valid,
   input  logic [7:0]           reg_op,
   input  logic [31:0]          reg_data,
   output logic                 reg_done,
   output logic [15:0]          ch_stat,
   output logic [31:0]          ch_ptr,
   output logic                 irq,        // a pulse
   output logic [31:0]          status,
   /* memory */
   output logic                 mem_req_valid,
   output logic [`PA_WIDTH-1:0] mem_req_addr,
   output logic [4:0]           mem_req_opcode,
   output logic [127:0]         mem_req_store_data,
   output logic [15:0]          mem_req_mask,
   input  logic                 mem_rsp_valid,
   input  logic [127:0]         mem_rsp_load_data);

   /* ---- AWACS ---- */
   logic [31:0] r_snd_ctrl, n_snd_ctrl;   /* as the window carries it */
   logic [31:0] r_codec, n_codec;         /* as the ISS holds it */
   logic [31:0] r_clip, n_clip;
   logic [31:0] r_bswap, n_bswap;
   logic [31:0] r_frames, n_frames;
   logic [31:0] t_aw_val;                 /* the ISS's value of aw_reg */

   function automatic logic [31:0] bswap32(input logic [31:0] v);
      bswap32 = {v[7:0], v[15:8], v[23:16], v[31:24]};
   endfunction

   wire [31:0] w_aw_v = bswap32(aw_wdata);
   /* the ISS's awacs_snd_ctrl is r_snd_ctrl; its rate field is [10:8] */
   wire [2:0] w_rate_code = r_snd_ctrl[10:8];
   wire [31:0] w_rate = (w_rate_code == 3'd0) ? 32'd44100 :
	       (w_rate_code == 3'd1) ? 32'd29400 :
	       (w_rate_code == 3'd2) ? 32'd22050 :
	       (w_rate_code == 3'd3) ? 32'd17640 :
	       (w_rate_code == 3'd4) ? 32'd14700 :
	       (w_rate_code == 3'd5) ? 32'd11025 :
	       (w_rate_code == 3'd6) ? 32'd8820 : 32'd7350;

   always_comb
     begin
	n_snd_ctrl = r_snd_ctrl;
	n_codec = r_codec;
	n_clip = r_clip;
	n_bswap = r_bswap;
	n_frames = r_frames;
	t_aw_val = (aw_reg == 3'd0) ? r_snd_ctrl :
		   (aw_reg == 3'd1) ? r_codec :
		   (aw_reg == 3'd2) ? 32'h00314000 :    /* available, Crystal, Screamer */
		   (aw_reg == 3'd3) ? r_clip :
		   (aw_reg == 3'd4) ? ((r_bswap != 32'd0) ? 32'd0 : 32'd1) :
		   (aw_reg == 3'd5) ? r_frames : 32'd0;
	if(aw_valid & aw_store)
	  begin
	     case(aw_reg)
	       3'd0:
		 begin
		    n_snd_ctrl = aw_wdata;
		 end
	       3'd1:
		 begin
		    n_codec = w_aw_v | {8'd0, w_aw_v[15:14], 22'd0};
		 end
	       3'd3:
		 begin
		    n_clip = aw_wdata;
		 end
	       3'd4:
		 begin
		    n_bswap = aw_wdata;
		 end
	       3'd5:
		 begin
		    n_frames = aw_wdata;
		 end
	       default:
		 begin
		 end
	     endcase // case (aw_reg)
	  end
	else if(aw_valid & (aw_reg == 3'd3))
	  begin
	     n_clip = 32'd0;
	  end
     end // always_comb

   assign aw_rdata = bswap32(t_aw_val);

   /* ---- the channel ---- */
   wire w_e_valid, w_e_rsp;
   wire [`PA_WIDTH-1:0] w_e_addr;
   wire [4:0] w_e_opcode;
   wire [127:0] w_e_data;
   wire [15:0] w_e_mask;
   wire [31:0] w_stat0, w_stat2;
   wire w_out_valid, w_out_ready;
   wire [7:0] w_out_byte;

   dbdma_engine #(.ROM_DDR(ROM_DDR)) u_dbdma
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

   /* ---- the sink: a frame per sample period; the capture ---- */
   logic [31:0]  r_acc, n_acc;      /* rate x cycles since the last frame */
   logic [2:0]   r_left, n_left;    /* bytes of this frame it may still take */
   logic [127:0] r_line, n_line;    /* the capture line being gathered */
   logic [3:0]   r_cnt, n_cnt;      /* its bytes */
   logic         r_full, n_full;    /* it is gathered; its write is pending */
   logic [31:0]  r_wptr, n_wptr;    /* bytes written to the ring */
   logic         r_quad, n_quad;

   wire [32:0] w_acc_next = {1'b0, r_acc} + {1'b0, w_rate};
   wire w_tick = (w_acc_next >= {1'b0, CLK_HZ});
   wire w_take = w_out_valid & w_out_ready;
   wire w_c_rsp;
   assign w_out_ready = (r_left != 3'd0) & !r_full;

   always_comb
     begin
	n_acc = w_tick ? 32'(w_acc_next - {1'b0, CLK_HZ}) : w_acc_next[31:0];
	n_left = r_left;
	n_line = r_line;
	n_cnt = r_cnt;
	n_full = r_full;
	n_wptr = r_wptr;
	n_quad = r_quad | w_stat0[3] | w_stat0[2];
	/* a period with the last frame unfinished is lost (an underrun) */
	if(w_take)
	  begin
	     n_left = r_left - 3'd1;
	  end
	else if(w_tick & (r_left == 3'd0))
	  begin
	     n_left = 3'd4;
	  end
	if(w_take)
	  begin
	     for(integer i = 0; i < 16; i = i + 1)
	       begin
		  if(r_cnt == 4'(i))
		    begin
		       n_line[8*i +: 8] = w_out_byte;
		    end
	       end
	     n_cnt = r_cnt + 4'd1;
	     n_full = (r_cnt == 4'd15);
	  end
	if(w_c_rsp)
	  begin
	     n_full = 1'b0;
	     n_wptr = r_wptr + 32'd16;
	  end
     end // always_comb

   always_ff @(posedge clk)
     begin
	if(reset)
	  begin
	     r_snd_ctrl <= 32'd0;
	     r_codec <= 32'd0;
	     r_clip <= 32'd0;
	     r_bswap <= 32'd0;
	     r_frames <= 32'd0;
	     r_acc <= 32'd0;
	     r_left <= 3'd0;
	     r_line <= 128'd0;
	     r_cnt <= 4'd0;
	     r_full <= 1'b0;
	     r_wptr <= 32'd0;
	     r_quad <= 1'b0;
	  end
	else
	  begin
	     r_snd_ctrl <= n_snd_ctrl;
	     r_codec <= n_codec;
	     r_clip <= n_clip;
	     r_bswap <= n_bswap;
	     r_frames <= n_frames;
	     r_acc <= n_acc;
	     r_left <= n_left;
	     r_line <= n_line;
	     r_cnt <= n_cnt;
	     r_full <= n_full;
	     r_wptr <= n_wptr;
	     r_quad <= n_quad;
	  end
     end // always_ff

   assign status = {r_wptr[31:4], w_rate_code, r_quad};

   /* ---- one memory access at a time: the engine's or the capture's ---- */
   typedef enum logic [1:0] { M_IDLE = 2'd0, M_ENG = 2'd1, M_CAP = 2'd2 } mux_t;
   mux_t r_mux, n_mux;
   assign w_e_rsp = (r_mux == M_ENG) & mem_rsp_valid;
   assign w_c_rsp = (r_mux == M_CAP) & mem_rsp_valid;

   always_comb
     begin
	n_mux = r_mux;
	case(r_mux)
	  M_IDLE:
	    begin
	       n_mux = r_full ? M_CAP : w_e_valid ? M_ENG : M_IDLE;
	    end
	  default:
	    begin
	       if(mem_rsp_valid)
		 begin
		    n_mux = M_IDLE;
		 end
	    end
	endcase // case (r_mux)
     end // always_comb

   always_ff @(posedge clk)
     begin
	r_mux <= reset ? M_IDLE : n_mux;
     end // always_ff

   wire [31:0] w_cap_addr = CAP_PA | {{(32 - CAP_LG){1'b0}}, r_wptr[CAP_LG-1:0]};
   assign mem_req_valid = (r_mux != M_IDLE);
   assign mem_req_addr = (r_mux == M_CAP) ? {{(`PA_WIDTH - 32){1'b0}}, w_cap_addr} : w_e_addr;
   assign mem_req_opcode = (r_mux == M_CAP) ? 5'd7 : w_e_opcode;
   assign mem_req_store_data = (r_mux == M_CAP) ? r_line : w_e_data;
   assign mem_req_mask = (r_mux == M_CAP) ? 16'hffff : w_e_mask;

endmodule // gc_sound

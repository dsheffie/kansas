// -----------------------------------------------------------------------------
// curio_scsi.sv -- Curio's SCSI in RTL: the 53C94 (ncr53c94.sv), its DBDMA
// channel (dbdma_engine.sv) and the register path of both (curio_regs.sv), on
// one memory port (dma_snoop_shim.sv's upstream side).  With hw = 0 only the
// engine is used, run by the ARM, which then has the chip too (phase 1).
// Sound out (gc_sound.sv) shares the register path and the memory port; it is
// the RTL's only with hw (snd_hw, the SoC's decode and the ARM's ops).
// -----------------------------------------------------------------------------
`include "machine.vh"
module curio_scsi #(parameter logic [31:0] ROM_DDR = 32'h10000000,
		    parameter int SEL_DIV = 1)
  (input  logic                 clk,
   input  logic                 reset,
   input  logic                 hw,
   input  logic [7:0]           present,
   /* the CPU's accesses */
   output logic                 room,
   input  logic                 sel,
   input  logic                 store,
   input  logic                 chip,
   input  logic [4:0]           regno,
   input  logic [31:0]          wdata,
   output logic                 done,
   output logic                 retry,
   output logic [31:0]          rdata,
   /* the ARM */
   input  logic [31:0]          cmd_data,
   input  logic [31:0]          cmd,
   output logic [31:0]          ack,            // {7'd0, the queue is empty, seq}
   output logic [31:0]          ack_data,
   output logic [31:0]          req,
   input  logic [31:0]          ans,
   output logic [31:0]          stat0,
   output logic [31:0]          stat1,
   output logic [31:0]          stat2,
   output logic [31:0]          stat3,
   output logic [31:0]          stat4,
   output logic [31:0]          stat5,
   /* interrupts */
   output logic                 dma_irq,        // a pulse
   output logic                 scsi_irq,       // a level
   /* sound */
   input  logic                 snd,            // the CPU's access is AWACS's / channel 8's
   output logic                 snd_irq,        // a pulse
   output logic [31:0]          snd_status,
   /* memory */
   output logic                 mem_req_valid,
   output logic [`PA_WIDTH-1:0] mem_req_addr,
   output logic [4:0]           mem_req_opcode,
   output logic [127:0]         mem_req_store_data,
   output logic [15:0]          mem_req_mask,
   input  logic                 mem_rsp_valid,
   input  logic [127:0]         mem_rsp_load_data);

   wire w_acc_ready, w_acc_valid, w_acc_store;
   wire [3:0] w_acc_reg;
   wire [7:0] w_acc_wdata, w_acc_rdata;
   wire w_reg_valid, w_reg_done;
   wire [7:0] w_reg_op;
   wire [31:0] w_reg_data;
   wire w_e_rsp, w_s_rsp;
   wire w_drq, w_in_valid, w_in_ready, w_out_ready, w_out_valid, w_in_want, w_out_want, w_quiet;
   wire [7:0] w_in_byte, w_out_byte;
   wire [31:0] w_req;

   wire w_e_valid, w_s_valid, w_a_valid;
   wire [`PA_WIDTH-1:0] w_e_addr, w_s_addr, w_a_addr;
   wire [4:0] w_e_opcode, w_s_opcode, w_a_opcode;
   wire [127:0] w_e_data, w_s_data, w_a_data;
   wire [15:0] w_e_mask, w_a_mask;
   wire w_a_rsp;
   wire w_aw_valid, w_aw_store, w_reg8_valid, w_reg8_done;
   wire [2:0] w_aw_reg;
   wire [31:0] w_aw_wdata, w_aw_rdata, w_ch8_ptr;
   wire [15:0] w_ch8_stat;

   /* with hw the engine sees only the ARM's op 48 */
   logic [31:0] r_cmd, n_cmd;
   always_comb
     begin
	n_cmd = (!hw | (cmd[7:0] == 8'h48)) ? cmd : r_cmd;
     end
   always_ff @(posedge clk)
     begin
	r_cmd <= reset ? 32'd0 : n_cmd;
     end

   curio_regs u_regs
     (
      .clk(clk),
      .reset(reset),
      .hw(hw),
      .room(room),
      .sel(sel),
      .store(store),
      .chip(chip),
      .snd(snd),
      .regno(regno),
      .wdata(wdata),
      .done(done),
      .retry(retry),
      .rdata(rdata),
      .cmd_data(cmd_data),
      .cmd(cmd),
      .ack(ack),
      .ack_data(ack_data),
      .acc_ready(w_acc_ready),
      .acc_valid(w_acc_valid),
      .acc_store(w_acc_store),
      .acc_reg(w_acc_reg),
      .acc_wdata(w_acc_wdata),
      .acc_rdata(w_acc_rdata),
      .reg_valid(w_reg_valid),
      .reg_op(w_reg_op),
      .reg_data(w_reg_data),
      .reg_done(w_reg_done),
      .ch_stat(stat2[31:16]),
      .ch_ptr(stat3),
      .aw_valid(w_aw_valid),
      .aw_store(w_aw_store),
      .aw_reg(w_aw_reg),
      .aw_wdata(w_aw_wdata),
      .aw_rdata(w_aw_rdata),
      .reg8_valid(w_reg8_valid),
      .reg8_done(w_reg8_done),
      .ch8_stat(w_ch8_stat),
      .ch8_ptr(w_ch8_ptr)
      );

   gc_sound #(.ROM_DDR(ROM_DDR)) u_sound
     (
      .clk(clk),
      .reset(reset),
      .aw_valid(w_aw_valid),
      .aw_store(w_aw_store),
      .aw_reg(w_aw_reg),
      .aw_wdata(w_aw_wdata),
      .aw_rdata(w_aw_rdata),
      .reg_valid(w_reg8_valid),
      .reg_op(w_reg_op),
      .reg_data(w_reg_data),
      .reg_done(w_reg8_done),
      .ch_stat(w_ch8_stat),
      .ch_ptr(w_ch8_ptr),
      .irq(snd_irq),
      .status(snd_status),
      .mem_req_valid(w_a_valid),
      .mem_req_addr(w_a_addr),
      .mem_req_opcode(w_a_opcode),
      .mem_req_store_data(w_a_data),
      .mem_req_mask(w_a_mask),
      .mem_rsp_valid(w_a_rsp),
      .mem_rsp_load_data(mem_rsp_load_data)
      );

   dbdma_engine #(.ROM_DDR(ROM_DDR)) u_dbdma
     (
      .clk(clk),
      .reset(reset),
      .cmd_data(cmd_data),
      .cmd(r_cmd),
      .stat0(stat0),
      .stat1(stat1),
      .stat2(stat2),
      .stat3(stat3),
      .stat4(stat4),
      .stat5(stat5),
      .irq(dma_irq),
      .dev_hw(hw),
      .reg_valid(w_reg_valid),
      .reg_op(w_reg_op),
      .reg_data(w_reg_data),
      .reg_done(w_reg_done),
      .dev_drq(w_drq),
      .in_valid(w_in_valid),
      .in_byte(w_in_byte),
      .in_ready(w_in_ready),
      .out_ready(w_out_ready),
      .out_valid(w_out_valid),
      .out_byte(w_out_byte),
      .in_want(w_in_want),
      .out_want(w_out_want),
      .quiet(w_quiet),
      .mem_req_valid(w_e_valid),
      .mem_req_addr(w_e_addr),
      .mem_req_opcode(w_e_opcode),
      .mem_req_store_data(w_e_data),
      .mem_req_mask(w_e_mask),
      .mem_rsp_valid(w_e_rsp),
      .mem_rsp_load_data(mem_rsp_load_data)
      );

   ncr53c94 #(.SEL_DIV(SEL_DIV)) u_chip
     (
      .clk(clk),
      .reset(reset),
      .acc_ready(w_acc_ready),
      .acc_valid(w_acc_valid),
      .acc_store(w_acc_store),
      .acc_reg(w_acc_reg),
      .acc_wdata(w_acc_wdata),
      .acc_rdata(w_acc_rdata),
      .irq(scsi_irq),
      .drq(w_drq),
      .in_valid(w_in_valid),
      .in_byte(w_in_byte),
      .in_ready(w_in_ready),
      .out_ready(w_out_ready),
      .out_valid(w_out_valid),
      .out_byte(w_out_byte),
      .ch_in_want(w_in_want),
      .ch_out_want(w_out_want),
      .ch_quiet(w_quiet),
      .present(present),
      .req(w_req),
      .ans(ans),
      .mem_req_valid(w_s_valid),
      .mem_req_addr(w_s_addr),
      .mem_req_opcode(w_s_opcode),
      .mem_req_store_data(w_s_data),
      .mem_rsp_valid(w_s_rsp),
      .mem_rsp_load_data(mem_rsp_load_data)
      );

   /* bit 17: the channel has a register quad for the ARM */
   assign req = {w_req[31:18], hw & (stat0[3] | stat0[2]), w_req[16:0]};

   /* one memory access at a time, in turn: the owner holds until its response,
    * and valid drops for a cycle between two.  Sound takes a turn when neither
    * SCSI master wants one, or when it did not have the last */
   typedef enum logic [1:0] { M_IDLE = 2'd0, M_ENG = 2'd1, M_CHIP = 2'd2, M_SND = 2'd3 } mux_t;
   mux_t r_mux, n_mux;
   logic r_last, n_last;           /* the chip had the last SCSI turn */
   logic r_snd_last, n_snd_last;   /* sound had the last turn */
   assign w_e_rsp = (r_mux == M_ENG) & mem_rsp_valid;
   assign w_s_rsp = (r_mux == M_CHIP) & mem_rsp_valid;
   assign w_a_rsp = (r_mux == M_SND) & mem_rsp_valid;

   always_comb
     begin
	n_mux = r_mux;
	n_last = r_last;
	n_snd_last = r_snd_last;
	case(r_mux)
	  M_IDLE:
	    begin
	       n_mux = (w_a_valid & (!(w_s_valid | w_e_valid) | !r_snd_last)) ? M_SND :
		       (w_s_valid & (!w_e_valid | !r_last)) ? M_CHIP : w_e_valid ? M_ENG : M_IDLE;
	    end
	  default:
	    begin
	       if(mem_rsp_valid)
		 begin
		    n_last = (r_mux == M_SND) ? r_last : (r_mux == M_CHIP);
		    n_snd_last = (r_mux == M_SND);
		    n_mux = M_IDLE;
		 end
	    end
	endcase // case (r_mux)
     end // always_comb

   always_ff @(posedge clk)
     begin
	if(reset)
	  begin
	     r_mux <= M_IDLE;
	     r_last <= 1'b0;
	     r_snd_last <= 1'b0;
	  end
	else
	  begin
	     r_mux <= n_mux;
	     r_last <= n_last;
	     r_snd_last <= n_snd_last;
	  end
     end // always_ff

   assign mem_req_valid = (r_mux != M_IDLE);
   assign mem_req_addr = (r_mux == M_SND) ? w_a_addr : (r_mux == M_CHIP) ? w_s_addr : w_e_addr;
   assign mem_req_opcode = (r_mux == M_SND) ? w_a_opcode : (r_mux == M_CHIP) ? w_s_opcode : w_e_opcode;
   assign mem_req_store_data = (r_mux == M_SND) ? w_a_data : (r_mux == M_CHIP) ? w_s_data : w_e_data;
   assign mem_req_mask = (r_mux == M_SND) ? w_a_mask : (r_mux == M_CHIP) ? 16'hffff : w_e_mask;

endmodule // curio_scsi

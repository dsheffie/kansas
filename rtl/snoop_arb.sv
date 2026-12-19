`include "machine.vh"
// -----------------------------------------------------------------------------
// snoop_arb.sv -- two requesters on the L2's one snoop port: the ARM's
// doorbell (arm_snoop.sv) and the DBDMA engine's dma_snoop_shim.  A grant
// lasts from the request to its snoop_done, so each requester sees only its own
// ack and done.  When both ask, the DMA engine goes first.
// -----------------------------------------------------------------------------
module snoop_arb
  (input  logic                 clk,
   input  logic                 reset,
   /* requester A: arm_snoop */
   input  logic                 a_req_valid,
   input  logic [`PA_WIDTH-1:0] a_req_addr,
   input  logic                 a_req_wbinv,
   output logic                 a_req_ack,
   output logic                 a_done,
   /* requester B: the DMA shim */
   input  logic                 b_req_valid,
   input  logic [`PA_WIDTH-1:0] b_req_addr,
   input  logic                 b_req_wbinv,
   output logic                 b_req_ack,
   output logic                 b_done,
   /* the L2 */
   output logic                 snp_req_valid,
   output logic [`PA_WIDTH-1:0] snp_req_addr,
   output logic                 snp_req_wbinv,
   input  logic                 snp_req_ack,
   input  logic                 snp_done);

   typedef enum logic [1:0] {A_IDLE = 2'd0, A_REQ = 2'd1, A_WAIT = 2'd2} state_t;

   state_t r_state, n_state;
   logic r_own_b, n_own_b;

   always_comb
     begin
	n_state = r_state;
	n_own_b = r_own_b;
	case(r_state)
	  A_IDLE:
	    begin
	       if(a_req_valid | b_req_valid)
		 begin
		    n_own_b = b_req_valid;
		    n_state = A_REQ;
		 end
	    end
	  A_REQ:
	    begin
	       if(snp_req_ack)
		 begin
		    n_state = A_WAIT;
		 end
	    end
	  A_WAIT:
	    begin
	       if(snp_done)
		 begin
		    n_state = A_IDLE;
		 end
	    end
	  default:
	    begin
	       n_state = A_IDLE;
	    end
	endcase // case (r_state)
     end // always_comb

   always_ff @(posedge clk)
     begin
	if(reset)
	  begin
	     r_state <= A_IDLE;
	     r_own_b <= 1'b0;
	  end
	else
	  begin
	     r_state <= n_state;
	     r_own_b <= n_own_b;
	  end
     end // always_ff

   assign snp_req_valid = (r_state == A_REQ);
   assign snp_req_addr = r_own_b ? b_req_addr : a_req_addr;
   assign snp_req_wbinv = r_own_b ? b_req_wbinv : a_req_wbinv;
   assign a_req_ack = (r_state == A_REQ) & snp_req_ack & !r_own_b;
   assign b_req_ack = (r_state == A_REQ) & snp_req_ack & r_own_b;
   assign a_done = (r_state == A_WAIT) & snp_done & !r_own_b;
   assign b_done = (r_state == A_WAIT) & snp_done & r_own_b;

endmodule // snoop_arb

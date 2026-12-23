/* cl_kansas_hello_test -- run f2/verif/hello.S on Kansas in the F2 shell
 * testbench.  The test does kansas_arm's job (arm/kansas_arm.cc, -f):
 *   1. load the DDR image from mkimg.py (the program at its PA, the reset stub
 *      at the reset vector in the ROM image) over PCIS;
 *   2. reset the core and resume it at the reset vector, as kansas_arm does;
 *   3. serve the window ring (somerset win_service.h) with the minimal board
 *      (sysboard.hh): the 16550's LSR reads "THR empty", a THR store is a
 *      console character, a word store to sim-control ends the run with that
 *      exit code.
 * Passes when the console line is the expected one and the exit code is 0.
 * Derived from henry's f2/verif/tests/cl_henry_linux_test.sv. */
`include "common_base_test.svh"

module cl_kansas_hello_test();

   import tb_type_defines_pkg::*;

   localparam string MANIFEST = "../../../boot/manifest.txt";   // from the sim run dir
   localparam int    MAX_WORDS = 1024 * 1024;
   localparam int    MAX_US = 2000;
   localparam string EXPECT = "kansas f2: hello";

   /* kansas_arm.cc's S00 registers (word index; OCL byte address = 4x) */
   localparam logic [15:0] REG_CONTROL0 = 16'h00 * 4, REG_STATUS = 16'h03 * 4,
			   REG_CONTROL = 16'h04 * 4, REG_RESUME_PC = 16'h05 * 4,
			   REG_BASE = 16'h06 * 4, REG_LAST_PC = 16'h07 * 4, REG_MAGIC = 16'h08 * 4,
			   REG_MASK = 16'h08 * 4, REG_INSNS = 16'h28 * 4;
   localparam logic [15:0] WIN_DB_ANS_LO = 16'h20 * 4, WIN_DB_ANS_HI = 16'h21 * 4,
			   WIN_DB_ANS_SEQ = 16'h22 * 4, WIN_DB_CONS = 16'h23 * 4;
   /* the registers kansas_arm zeroes before the reset */
   localparam int N_ZERO = 13;
   localparam logic [7:0] ZERO_REGS [N_ZERO] = '{8'h20, 8'h21, 8'h22, 8'h23, 8'h2a, 8'h35, 8'h36,
						 8'h0d, 8'h37, 8'h18, 8'h19, 8'h1a, 8'h1c};
   localparam logic [31:0] MAGIC = 32'h7370696d;
   localparam logic [31:0] DRAM_MASK = (32'd496 << 20) - 32'd1;
   localparam logic [31:0] RESET_PC = 32'hfff00100;
   /* the window's staging region (win_service.h) */
   localparam logic [63:0] WIN_STG = 64'h1e000000;
   localparam logic [63:0] WIN_PROD = WIN_STG + 64'h60;
   localparam logic [63:0] WIN_RING = WIN_STG + 64'h200000;
   localparam int          WIN_N = 65536;
   /* the minimal board (somerset interpret.hh) */
   localparam logic [43:0] UART_PA = 44'hf0000000;
   localparam logic [43:0] SIMCTL_PA = 44'hf0001000;

   bit [31:0]    r_img [0:MAX_WORDS-1];
   logic [31:0]  r_q [$];
   int           r_errors;
   int           r_cons;
   int           r_records;
   bit           r_halted;
   logic [31:0]  r_exit;
   string        r_line;
   string        r_console;

   /* one 32-bit word of DDR (little-endian bytes, as the ARM reads them) */
   task automatic ddr_rd32(input logic [63:0] addr, output logic [31:0] v);
      logic [511:0] beat;
      tb.peek_pcis(.addr({addr[63:6], 6'd0}), .data(beat));
      v = beat[{addr[5:2], 5'd0} +: 32];
   endtask

   /* serve every published record; one pass of the ARM's loop */
   task automatic serve_window();
      logic [31:0] prod, w0, w1, w2, w3, cons32;
      logic [63:0] h, lanes, rec, v;
      logic [13:0] recno;
      logic [43:0] pa;
      logic [7:0]  mask;
      int          off, bytes;
      ddr_rd32(WIN_PROD, prod);
      /* compare 32-bit vectors: XSIM 2025.1 evaluated prod != 32'(r_cons) as
       * false with prod 1 and r_cons 0, so the ring was never served */
      cons32 = r_cons;
      while(prod != cons32)
	begin
	   rec = WIN_RING + 64'(16 * (r_cons % WIN_N));
	   ddr_rd32(rec, w0);
	   ddr_rd32(rec + 4, w1);
	   ddr_rd32(rec + 8, w2);
	   ddr_rd32(rec + 12, w3);
	   h = {w1, w0};
	   lanes = {w3, w2};
	   recno = h[13:0];
	   pa = {h[54:14], 3'd0};
	   mask = h[62:55];
	   off = 0;
	   while((off < 8) && !mask[off])
	     begin
		off++;
	     end
	   bytes = $countones(mask);
	   if((recno != 14'(r_cons + 1)) || (mask == 8'd0))
	     begin
		$error("window: bad record %016x in slot %0d (expected recno %0d)", h, r_cons % WIN_N,
		       (r_cons + 1) & 16'h3fff);
		r_errors++;
	     end
	   pa = pa + 44'(off);
	   if(!h[63])
	     begin
		/* a store */
		v = lanes >> (8 * off);
		if((bytes == 1) && (pa == UART_PA))
		  begin
		     if(v[7:0] == 8'h0a)
		       begin
			  $display("[%t] CONSOLE: %s", $realtime, r_line);
			  r_console = r_line;
			  r_line = "";
		       end
		     else if(v[7:0] != 8'h0d)
		       begin
			  r_line = {r_line, string'(v[7:0])};
		       end
		  end
		else if((bytes == 4) && (pa == SIMCTL_PA))
		  begin
		     /* the guest's big-endian word, in DDR byte order */
		     r_exit = {v[7:0], v[15:8], v[23:16], v[31:24]};
		     r_halted = 1'b1;
		  end
	     end
	   else
	     begin
		/* a load: the 16550's LSR says THR empty, everything else reads 0 */
		v = 64'd0;
		if((bytes == 1) && (pa == UART_PA + 44'd5))
		  begin
		     v = 64'h60;
		  end
		lanes = v << (8 * off);
		tb.poke_ocl(.addr(WIN_DB_ANS_LO), .data(lanes[31:0]));
		tb.poke_ocl(.addr(WIN_DB_ANS_HI), .data(lanes[63:32]));
		tb.poke_ocl(.addr(WIN_DB_ANS_SEQ), .data({18'd0, recno}));
	     end
	   r_cons++;
	   r_records++;
	   tb.poke_ocl(.addr(WIN_DB_CONS), .data(32'(r_cons)));
	   ddr_rd32(WIN_PROD, prod);
	   cons32 = r_cons;
	end
   endtask

   initial begin
      int fd;
      logic [63:0] ddr;
      int nwords;
      string hexf;
      logic [31:0] r;
      int polls;
      longint t_start;

      r_errors = 0;
      r_cons = 0;
      r_records = 0;
      r_halted = 1'b0;
      r_exit = 32'hffffffff;
      r_line = "";
      r_console = "";

      tb.power_up(.clk_recipe_a(ClockRecipe::A0));
      tb.poke_stat(.addr(8'h0c), .intf("ddr"), .data(32'h0000_0000));
      tb.poke_stat(.addr(8'h0c), .intf("ddr"), .data(32'h0000_0001));
      tb.poke_stat(.addr(8'h0c), .intf("ddr"), .data(32'h0000_0000));
`ifndef AXI_MEMORY_MODEL
      tb.nsec_delay(27000);
`endif

      tb.peek_ocl(.addr(REG_MAGIC), .data(r));
      if(r != MAGIC)
	begin
	   $error("register 8 reads %08x, not the magic %08x", r, MAGIC);
	   r_errors++;
	end

      // ---- 1. load the image; zero the window's prod ----
      fd = $fopen(MANIFEST, "r");
      if(fd == 0)
	begin
	   $fatal(1, "cannot open %s (run setup_cl.sh with KANSAS_TEST_ELF=)", MANIFEST);
	end
      while($fscanf(fd, "%h %h %s\n", ddr, nwords, hexf) == 3)
	begin
	   if(nwords > MAX_WORDS)
	     begin
		$fatal(1, "region %s: %0d words > MAX_WORDS", hexf, nwords);
	     end
	   $readmemh(hexf, r_img, 0, nwords - 1);
	   $display("[%t] loading %0d bytes at DDR %h", $realtime, nwords * 4, ddr);
	   for(int w = 0; w < nwords; w += 1024)
	     begin
		r_q.delete();
		for(int k = w; (k < w + 1024) && (k < nwords); k++)
		  begin
		     r_q.push_back(r_img[k]);
		  end
		tb.poke_pcis_wc(.addr(ddr + 64'(w) * 4), .data(r_q));
	     end
	end
      $fclose(fd);
      tb.poke_pcis(.addr({WIN_PROD[63:6], 6'd0}), .data(512'd0), .strb(64'hffff_ffff_ffff_ffff));
      $display("[%t] image loaded", $realtime);

      // ---- 2. reset, then resume at the reset vector (kansas_arm's sequence) ----
      tb.poke_ocl(.addr(REG_BASE), .data(32'h0000_0000));
      tb.poke_ocl(.addr(REG_MASK), .data(DRAM_MASK));
      tb.poke_ocl(.addr(REG_CONTROL0), .data(32'h0000_0000));
      for(int i = 0; i < N_ZERO; i++)
	begin
	   tb.poke_ocl(.addr({6'd0, ZERO_REGS[i], 2'd0}), .data(32'h0000_0000));
	end
      tb.poke_ocl(.addr(REG_RESUME_PC), .data(RESET_PC));
      tb.poke_ocl(.addr(REG_CONTROL), .data(32'h0000_0001));   // CTRL_RESET
      #10us;
      tb.poke_ocl(.addr(REG_CONTROL), .data(32'h0000_0000));
      polls = 0;
      do
	begin
	   #5us;
	   tb.peek_ocl(.addr(REG_STATUS), .data(r));
	   polls++;
	end
      while(!r[0] && (polls < 160));
      if(!r[0])
	begin
	   $fatal(1, "the core is not ready after reset (status %08x)", r);
	end
      tb.poke_ocl(.addr(REG_CONTROL), .data(32'h0000_0002));   // CTRL_RESUME
      tb.poke_ocl(.addr(REG_CONTROL), .data(32'h0000_0000));
      $display("[%t] running from %08x", $realtime, RESET_PC);
      t_start = $time;

      // ---- 3. the window, until sim-control or MAX_US ----
      while(!r_halted && (($time - t_start) < (MAX_US * 1us)))
	begin
	   serve_window();
	   #1us;
	end
      tb.peek_ocl(.addr(REG_INSNS), .data(r));
      $display("[%t] %0d records served, %0d instructions retired", $realtime, r_records, r);
      tb.peek_ocl(.addr(REG_LAST_PC), .data(r));
      $display("[%t] last pc %08x", $realtime, r);
      if(!r_halted)
	begin
	   logic [511:0] beat;
	   tb.peek_ocl(.addr(16'h21 * 4), .data(r));
	   $display("[%t] window held load %08x", $realtime, r);
	   tb.peek_pcis(.addr({WIN_PROD[63:6], 6'd0}), .data(beat));
	   $display("[%t] staging beat %h", $realtime, beat);
	   tb.peek_pcis(.addr(WIN_RING), .data(beat));
	   $display("[%t] ring beat 0 %h", $realtime, beat);
	end
      if(!r_halted)
	begin
	   $error("no sim-control exit within %0d us", MAX_US);
	   r_errors++;
	end
      else if(r_exit != 32'd0)
	begin
	   $error("sim-control exit code %0d", r_exit);
	   r_errors++;
	end
      if(r_console != EXPECT)
	begin
	   $error("console line \"%s\", expected \"%s\"", r_console, EXPECT);
	   r_errors++;
	end

      tb.power_down();
      if(r_errors != 0)
	begin
	   $display("cl_kansas_hello_test: %0d error(s)", r_errors);
	end
      else
	begin
	   $display("cl_kansas_hello_test: PASS (%0d us after the resume)", ($time - t_start) / 1us);
	end
      /* the kit passes on its own error_count: fold in this test's errors too */
      report_pass_fail_status(r_errors == 0);
      $finish;
   end

endmodule // cl_kansas_hello_test

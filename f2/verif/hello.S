/* hello.S -- the F2 XSIM test program (cl_kansas_hello_test) for the minimal
 * board (Linux's: kansas_arm -f, kansas_core -s -f).  The board's reset stub
 * (sysboard_reset_stub) enters _start in real mode.  It exercises every path
 * the host serves: DDR reads (the code), a DDR store and load, window loads
 * (the 16550's LSR before each character) and window stores (THR), then ends
 * the run through sim-control with exit code 0, or n when check n failed.
 *   clang -target powerpc-unknown-linux-gnu -c hello.S -o hello.o
 *   ld.lld -N -static -e _start -Ttext=0x10000 hello.o -o hello.elf */
	.set UART_HI, 0xf000		/* 16550 at 0xf0000000: THR +0, LSR +5 */
	.set SIMCTL_HI, 0xf000
	.set SIMCTL_LO, 0x1000

	.text
	.globl _start
_start:
	lis 31, UART_HI
	/* a DDR store and load */
	lis 3, scratch@ha
	addi 3, 3, scratch@l
	lis 4, 0x1234
	ori 4, 4, 0x5678
	stw 4, 0(3)
	lwz 5, 0(3)
	cmpw 4, 5
	li 6, 1
	bne fail
	/* the message, a byte at a time once LSR says THR is empty */
	lis 3, msg@ha
	addi 3, 3, msg@l
1:	lbz 4, 0(3)
	cmpwi 4, 0
	beq 3f
2:	lbz 5, 5(31)
	andi. 5, 5, 0x20
	beq 2b
	stb 4, 0(31)
	addi 3, 3, 1
	b 1b
3:	li 6, 0
fail:
	lis 30, SIMCTL_HI
	stw 6, SIMCTL_LO(30)
4:	b 4b

	.data
	.balign 16
scratch:
	.long 0
msg:
	.asciz "kansas f2: hello\n"

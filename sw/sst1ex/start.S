/* sst1ex entry: loaded into RAM by ppc_iss --mac ROM -f, real mode */
	.section .start, "ax"
	.globl	_start
_start:
	lis	%r1, __stack_top@ha
	addi	%r1, %r1, __stack_top@l
	li	%r0, 0
	stwu	%r0, -16(%r1)
	bl	sst1ex_main
1:	b	1b

	/* the bus trace, from mktrace.py */
	.section .trace, "a"
	.globl	g_trace
	.balign	16
g_trace:
	.incbin	TRACE
	.globl	g_trace_end
g_trace_end:

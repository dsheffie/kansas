/* scsiex reset + exception vectors.  The image is a 4 MB Kansas "ROM" at
 * pa 0xffc00000; this section links at 0xfff00000 (image offset 0x300000),
 * where MSR[IP]=1 puts the vectors.  The core resets at 0xfff00100. */
	.section .vectors, "ax"
	.globl _vectors
_vectors:
	.macro VEC n
	.org	\n
	mtspr	272, %r3
	li	%r3, \n
	b	trap_common
	.endm
	VEC 0x000
	.org	0x100
	b	_start
	VEC 0x200
	VEC 0x300
	VEC 0x400
	VEC 0x500
	VEC 0x600
	VEC 0x700
	VEC 0x800
	VEC 0x900
	VEC 0xa00
	VEC 0xb00
	VEC 0xc00
	VEC 0xd00
	VEC 0xe00
	VEC 0xf00
	VEC 0x1000
	VEC 0x1100
	VEC 0x1200
	VEC 0x1300
	VEC 0x1400
	.org	0x3000

	.text
	.globl _start
_start:
	/* real mode, vectors in ROM, machine check on, FP/IRQs off */
	lis	%r3, 0x0000
	ori	%r3, %r3, 0x1040		/* ME | IP */
	mtmsr	%r3
	isync
	lis	%r1, __stack_top@ha
	addi	%r1, %r1, __stack_top@l
	li	%r0, 0
	stwu	%r0, -16(%r1)
	/* copy .data from ROM, zero .bss */
	lis	%r3, __data_lma@ha
	addi	%r3, %r3, __data_lma@l
	lis	%r4, __data_start@ha
	addi	%r4, %r4, __data_start@l
	lis	%r5, __data_end@ha
	addi	%r5, %r5, __data_end@l
1:	cmplw	%r4, %r5
	bge	2f
	lwz	%r6, 0(%r3)
	stw	%r6, 0(%r4)
	addi	%r3, %r3, 4
	addi	%r4, %r4, 4
	b	1b
2:	lis	%r4, __bss_start@ha
	addi	%r4, %r4, __bss_start@l
	lis	%r5, __bss_end@ha
	addi	%r5, %r5, __bss_end@l
3:	cmplw	%r4, %r5
	bge	4f
	stw	%r0, 0(%r4)
	addi	%r4, %r4, 4
	b	3b
4:	bl	scsiex_main
5:	b	5b

	/* %r3 = vector; the interrupted %r3 is in SPRG0.  Reports and halts. */
trap_common:
	lis	%r1, __trap_stack@ha
	addi	%r1, %r1, __trap_stack@l
	mfspr	%r4, 26
	mfspr	%r5, 27
	mfspr	%r6, 19
	mfspr	%r7, 18
	bl	scsiex_trap
6:	b	6b

/* sst1ex: a bare-metal test of the SST-1 (3dfx Voodoo Graphics) card in a
 * Power Macintosh PCI slot.  Finds the card, sizes and maps its window, checks
 * the byte lanes and the vertical retrace, then replays a recorded Glide
 * session (sst1ref's traces) through the CPU, Bandit and the card; the host
 * compares the displayed frames with the golden ones (run.sh). */
#include <stdint.h>

#define GC_BASE         0xf3000000u
#define ESCC_A_DATA     (GC_BASE + 0x13030u)
#define BANDIT_CFG_ADDR 0xf2800000u
#define BANDIT_CFG_DATA 0xf2c00000u
#define GC_IDSEL        16
#define SST1_BASE       0x90000000u
#define SST1_LFB        (SST1_BASE + 0x400000u)

extern "C" const uint32_t g_trace[], g_trace_end[];

static uint32_t g_fail;

static inline void st8(uint32_t a, uint8_t v) {
  *reinterpret_cast<volatile uint8_t *>(a) = v;
  asm volatile("eieio" ::: "memory");
}
static inline uint8_t ld8(uint32_t a) {
  return *reinterpret_cast<volatile uint8_t *>(a);
}
static inline void st32_be(uint32_t a, uint32_t v) {
  *reinterpret_cast<volatile uint32_t *>(a) = v;
  asm volatile("eieio" ::: "memory");
}
static inline uint32_t ld32_be(uint32_t a) {
  return *reinterpret_cast<volatile uint32_t *>(a);
}
static inline void st32_le(uint32_t a, uint32_t v) {
  asm volatile("stwbrx %0, 0, %1; eieio" :: "r"(v), "r"(a) : "memory");
}
static inline uint32_t ld32_le(uint32_t a) {
  uint32_t v;
  asm volatile("lwbrx %0, 0, %1; eieio" : "=r"(v) : "r"(a) : "memory");
  return v;
}
static inline void st16_le(uint32_t a, uint32_t v) {
  asm volatile("sthbrx %0, 0, %1; eieio" :: "r"(v), "r"(a) : "memory");
}
static inline uint32_t ld16_le(uint32_t a) {
  uint32_t v;
  asm volatile("lhbrx %0, 0, %1; eieio" : "=r"(v) : "r"(a) : "memory");
  return v;
}

static uint32_t cfg_rd(uint32_t idsel, uint32_t reg) {
  st32_le(BANDIT_CFG_ADDR, (1u << idsel) | (reg & 0xfcu));
  return ld32_le(BANDIT_CFG_DATA);
}
static void cfg_wr(uint32_t idsel, uint32_t reg, uint32_t v) {
  st32_le(BANDIT_CFG_ADDR, (1u << idsel) | (reg & 0xfcu));
  st32_le(BANDIT_CFG_DATA, v);
}

static void puts_(const char *s) {
  while(*s) {
    if(*s == '\n') {
      st8(ESCC_A_DATA, '\r');
    }
    st8(ESCC_A_DATA, static_cast<uint8_t>(*s++));
  }
}
static void puthex(uint32_t v) {
  for(int i = 7; i >= 0; i--) {
    st8(ESCC_A_DATA, static_cast<uint8_t>("0123456789abcdef"[(v >> (4 * i)) & 0xf]));
  }
}
static void check(const char *what, uint32_t got, uint32_t want) {
  puts_(what);
  puts_(" ");
  puthex(got);
  if(got != want) {
    puts_(" want ");
    puthex(want);
    puts_(" FAIL\n");
    g_fail++;
    return;
  }
  puts_(" ok\n");
}

/* bounded, so that a card without a retrace fails and does not hang */
static uint32_t wait_retrace(uint32_t level) {
  for(uint32_t i = 0; i < 4000000; i++) {
    if(((ld32_le(SST1_BASE) >> 6) & 1u) == level) {
      return 1;
    }
  }
  return 0;
}

static void lanes() {
  /* 5:6:5 to the front buffer, no pixel pipeline */
  st32_le(SST1_BASE + 0x114, 0);
  st32_le(SST1_LFB, 0x11223344);
  check("lfb word", ld32_le(SST1_LFB), 0x11223344);
  check("lfb word, big-endian", ld32_be(SST1_LFB), 0x44332211);
  check("lfb half 0", ld16_le(SST1_LFB), 0x3344);
  check("lfb half 1", ld16_le(SST1_LFB + 2), 0x1122);
  check("lfb byte 1", ld8(SST1_LFB + 1), 0x33);
  st16_le(SST1_LFB + 2, 0xabcd);
  check("lfb half 1 written", ld32_le(SST1_LFB), 0xabcd3344);
  st16_le(SST1_LFB, 0x5678);
  check("lfb half 0 written", ld32_le(SST1_LFB), 0xabcd5678);
  /* what a big-endian driver does: byte swizzle (12) and word swap (11) on
   * writes, so that a native word holds the left pixel in its high half */
  st32_le(SST1_BASE + 0x114, (1u << 12) | (1u << 11));
  st32_be(SST1_LFB, 0x12345678);
  check("lfb native word, swizzled", ld32_le(SST1_LFB), 0x56781234);
  st32_le(SST1_BASE + 0x114, 0);
}

static void replay(uint32_t idsel) {
  uint32_t n = 0, frames = 0, reads = 0, bad = 0;
  for(const uint32_t *r = g_trace; r != g_trace_end; r += 4, n++) {
    const uint32_t a = SST1_BASE + (r[1] << 2);
    switch(r[0])
      {
      case 0:
	if(r[3] == 0xffffffffu) {
	  st32_le(a, r[2]);
	}
	else if(r[3] == 0xffffu) {
	  st16_le(a, r[2]);
	}
	else {
	  st16_le(a + 2, r[2] >> 16);
	}
	break;
      case 1: {
	const uint32_t v = ld32_le(a);
	/* only the frame buffer: the registers depend on timing */
	if(r[1] >= 0x100000u) {
	  reads++;
	  bad += (v != r[2]);
	}
	break;
      }
      case 2:
	frames++;
	break;
      default:
	/* the card's own registers; the header is ours */
	if(r[1] >= 0x40) {
	  cfg_wr(idsel, r[1], r[2]);
	}
	break;
      }
  }
  puts_("replayed ");
  puthex(n);
  puts_(" records, ");
  puthex(frames);
  puts_(" frames, ");
  puthex(reads);
  puts_(" frame buffer reads compared\n");
  check("reads that differ", bad, 0);
}

extern "C" void sst1ex_main() {
  uint32_t idsel = 0;
  cfg_wr(GC_IDSEL, 0x10, GC_BASE);
  cfg_wr(GC_IDSEL, 0x04, 2);
  puts_("sst1ex: console up\n");
  for(uint32_t i = 11; i < 32; i++) {
    if(cfg_rd(i, 0) == 0x0001121au) {
      idsel = i;
    }
  }
  check("card at IDSEL", idsel, 13);
  if(idsel) {
    check("class, revision", cfg_rd(idsel, 8), 0x04000002);
    cfg_wr(idsel, 0x10, 0xffffffffu);
    check("BAR 0 size", cfg_rd(idsel, 0x10), 0xff000000u);
    cfg_wr(idsel, 0x10, SST1_BASE);
    check("silent until enabled", ld32_le(SST1_BASE), 0xffffffffu);
    cfg_wr(idsel, 0x04, 2);
    check("retrace ends", wait_retrace(1), 1);
    check("retrace starts", wait_retrace(0), 1);
    check("retrace ends again", wait_retrace(1), 1);
    check("status", ld32_le(SST1_BASE), 0x0ffff07fu);
    check("status, config space", cfg_rd(idsel, 0x4c), 0x0ffff07fu);
    lanes();
    replay(idsel);
  }
  puts_(g_fail ? "SST1EX FAIL\n" : "SST1EX PASS\n");
}

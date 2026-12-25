/* scsiex: a bare-metal SCSI exerciser for Kansas (Power Mac 8600 SoC),
 * packaged as a 4 MB ROM image.  See DESIGN.md.  Step 1: console + timebase. */
#include <stdint.h>
#include "expect.h"

#define GC_BASE      0xf3000000u
#define ESCC_A_DATA  (GC_BASE + 0x13030u)   /* MacRISC addressing (mac_escc.cc) */
#define VIA_BASE     (GC_BASE + 0x16000u)   /* registers every 0x200 */
#define CURIO_BASE   (GC_BASE + 0x10000u)   /* 53C94, registers every 0x10 */

static inline void st8(uint32_t a, uint8_t v) {
  *reinterpret_cast<volatile uint8_t *>(a) = v;
  asm volatile("eieio" ::: "memory");
}

/* Bandit (mac_board.hh pci_host_t bandit{0xf2000000}): CONFIG_ADDR at +0x800000,
 * CONFIG_DATA at +0xc00000, little-endian on the bus, so byte-reversed stores. */
#define BANDIT_CFG_ADDR 0xf2800000u
#define BANDIT_CFG_DATA 0xf2c00000u
#define GC_IDSEL        16           /* bandit.dev[16] = Grand Central */

static inline void st32_le(uint32_t a, uint32_t v) {
  asm volatile("stwbrx %0, 0, %1; eieio" :: "r"(v), "r"(a) : "memory");
}

static void pci_cfg_write(uint32_t idsel, uint32_t reg, uint32_t v) {
  st32_le(BANDIT_CFG_ADDR, (1u << idsel) | (reg & 0xfcu));
  st32_le(BANDIT_CFG_DATA, v);
}

static inline uint8_t ld8(uint32_t a) {
  const uint8_t v = *reinterpret_cast<volatile uint8_t *>(a);
  asm volatile("eieio" ::: "memory");
  return v;
}

static inline uint32_t mftb_lo() {
  uint32_t v;
  asm volatile("mftb %0" : "=r"(v));
  return v;
}

static void putc_(char c) {
  if(c == '\n') {
    st8(ESCC_A_DATA, '\r');
  }
  st8(ESCC_A_DATA, static_cast<uint8_t>(c));
}

static void puts_(const char *s) {
  while(*s) {
    putc_(*s++);
  }
}

static void puthex(uint32_t v, int digits) {
  for(int i = digits - 1; i >= 0; i--) {
    putc_("0123456789abcdef"[(v >> (4 * i)) & 0xf]);
  }
}

/* "[t=xxxxxxxx] " prefix: timebase ticks, for cross-platform comparison */
static void stamp() {
  puts_("[t=");
  puthex(mftb_lo(), 8);
  puts_("] ");
}

extern "C" void scsiex_trap(uint32_t vec, uint32_t srr0, uint32_t srr1, uint32_t dar, uint32_t dsisr) {
  stamp();
  puts_("TRAP vec=");
  puthex(vec, 4);
  puts_(" srr0=");
  puthex(srr0, 8);
  puts_(" srr1=");
  puthex(srr1, 8);
  puts_(" dar=");
  puthex(dar, 8);
  puts_(" dsisr=");
  puthex(dsisr, 8);
  puts_("\nSCSIEX DONE pass=0 fail=1\n");
}

static int g_pass = 0, g_fail = 0;

static void putdec(uint32_t v) {
  char b[12];
  int n = 0;
  do {
    b[n++] = static_cast<char>('0' + v % 10);
    v /= 10;
  } while(v);
  while(n) {
    putc_(b[--n]);
  }
}

static void result(bool ok) {
  if(ok) {
    g_pass++;
    puts_(" -> ok\n");
  }
  else {
    g_fail++;
    puts_(" -> FAIL\n");
  }
}

/* ---- test 1: the VIA T1 rate against the timebase.  On a real Mac T1 counts
 * at 783.36 kHz; here the host's VIA runs on its wall clock, so the ratio is
 * a direct readout of host time vs core time on each platform. ---- */
static void via_wr(int r, uint8_t v) {
  st8(VIA_BASE + 0x200u * r, v);
}

static uint8_t via_rd(int r) {
  return ld8(VIA_BASE + 0x200u * r);
}

static void test_via_rate() {
  for(int rep = 0; rep < 3; rep++) {
    via_wr(6, 0xff);   /* T1 latch low */
    via_wr(5, 0xff);   /* T1 counter high: loads and starts T1 = 0xffff */
    const uint32_t t0 = mftb_lo();
    while(mftb_lo() - t0 < 20000u) {
    }
    const uint8_t lo = via_rd(4);
    const uint8_t hi = via_rd(5);
    const uint32_t t1 = mftb_lo();
    const uint32_t via_ticks = 0xffffu - ((static_cast<uint32_t>(hi) << 8) | lo);
    stamp();
    puts_("via-rate rep ");
    putdec(rep);
    puts_(": tb ");
    putdec(t1 - t0);
    puts_(" via_ticks ");
    putdec(via_ticks);
    result(via_ticks > 0 and via_ticks < 0xffffu);
  }
}

/* ---- 53C94 by polled I/O ---- */
enum {
  ESP_TCL = 0, ESP_TCM = 1, ESP_FIFO = 2, ESP_CMD = 3, ESP_STAT = 4, ESP_DEST = 4,
  ESP_INTR = 5, ESP_TIMEOUT = 5, ESP_SEQ = 6, ESP_FFLAGS = 7, ESP_CFG1 = 8, ESP_CLKF = 9,
  ESP_CFG2 = 0xb,
};
enum {
  C_NOP = 0x00, C_FLUSH = 0x01, C_RESET_DEV = 0x02, C_XFER = 0x10, C_ICCS = 0x11,
  C_MSG_ACC = 0x12, C_SELECT = 0x41,
};
enum { PH_DATA_OUT = 0, PH_DATA_IN = 1, PH_CMD = 2, PH_STATUS = 3, PH_MSG_OUT = 6, PH_MSG_IN = 7 };

static void esp_wr(int r, uint8_t v) {
  st8(CURIO_BASE + 0x10u * r, v);
}

static uint8_t esp_rd(int r) {
  return ld8(CURIO_BASE + 0x10u * r);
}

struct esp_int_t {
  bool ok;   /* false: no interrupt before the timeout */
  uint8_t stat, seq, intr;
};

/* wait for STAT.INT, then read STAT, SEQ and INTR (which clears it) */
static esp_int_t esp_wait(uint32_t tb_limit) {
  esp_int_t r = {false, 0, 0, 0};
  const uint32_t t0 = mftb_lo();
  while(mftb_lo() - t0 < tb_limit) {
    const uint8_t st = esp_rd(ESP_STAT);
    if(st & 0x80) {
      r.ok = true;
      r.stat = st;
      r.seq = esp_rd(ESP_SEQ);
      r.intr = esp_rd(ESP_INTR);
      return r;
    }
  }
  return r;
}

static void print_int(const esp_int_t &e) {
  if(not e.ok) {
    puts_(" (no interrupt)");
    return;
  }
  puts_(" stat=");
  puthex(e.stat, 2);
  puts_(" seq=");
  puthex(e.seq, 2);
  puts_(" intr=");
  puthex(e.intr, 2);
}

static const uint32_t TB_WAIT = 20000000u;   /* a generous bound on any one step */

static void esp_init() {
  esp_wr(ESP_CMD, C_RESET_DEV);
  esp_wr(ESP_CMD, C_NOP);
  esp_wr(ESP_CFG1, 0x07);      /* our bus ID 7 */
  esp_wr(ESP_CLKF, 0x02);
  esp_wr(ESP_TIMEOUT, 0x93);   /* selection timeout */
  esp_wr(ESP_CFG2, 0x00);
  /* drain a stale interrupt, if any */
  (void)esp_rd(ESP_INTR);
}

/* one command, polled.  Returns the SCSI status byte, or -1 (no target), -2
 * (protocol trouble).  *n_in = data-in bytes received into buf. */
static int esp_cmd(int id, const uint8_t *cdb, int cdb_len, uint8_t *buf, int buf_len, int *n_in) {
  *n_in = 0;
  esp_wr(ESP_CMD, C_FLUSH);
  esp_wr(ESP_DEST, static_cast<uint8_t>(id));
  for(int i = 0; i < cdb_len; i++) {
    esp_wr(ESP_FIFO, cdb[i]);
  }
  esp_wr(ESP_CMD, C_SELECT);
  esp_int_t e = esp_wait(TB_WAIT);
  if(not e.ok) {
    puts_(" select:");
    print_int(e);
    return -2;
  }
  if(e.intr & 0x20) {   /* disconnect: selection timed out */
    return -1;
  }
  for(int steps = 0; steps < 65536; steps++) {
    const int ph = e.stat & 7;
    if(ph == PH_DATA_IN) {
      esp_wr(ESP_CMD, C_XFER);
      e = esp_wait(TB_WAIT);
      int n = esp_rd(ESP_FFLAGS) & 0x1f;
      while(n--) {
	const uint8_t b = esp_rd(ESP_FIFO);
	if(*n_in < buf_len) {
	  buf[*n_in] = b;
	}
	(*n_in)++;
      }
      if(not e.ok) {
	puts_(" data-in:");
	print_int(e);
	return -2;
      }
    }
    else if(ph == PH_STATUS) {
      esp_wr(ESP_CMD, C_ICCS);
      e = esp_wait(TB_WAIT);
      const uint8_t status = esp_rd(ESP_FIFO);
      const uint8_t msg = esp_rd(ESP_FIFO);
      esp_wr(ESP_CMD, C_MSG_ACC);
      const esp_int_t d = esp_wait(TB_WAIT);
      if(not e.ok or not d.ok or msg != 0 or not (d.intr & 0x20)) {
	puts_(" status:");
	print_int(e);
	puts_(" msg=");
	puthex(msg, 2);
	puts_(" accept:");
	print_int(d);
	return -2;
      }
      return status;
    }
    else {
      puts_(" unexpected phase ");
      putdec(static_cast<uint32_t>(ph));
      print_int(e);
      return -2;
    }
  }
  puts_(" too many steps");
  return -2;
}

static uint32_t fnv1a(const uint8_t *p, int n) {
  uint32_t h = 2166136261u;
  for(int i = 0; i < n; i++) {
    h = (h ^ p[i]) * 16777619u;
  }
  return h;
}

static uint8_t g_buf[8192];

static void test_esp() {
  esp_init();
  stamp();
  puts_("esp init");
  result(true);
  int disk = -1;
  for(int id = 0; id < 7; id++) {
    const uint8_t tur[6] = {0x00, 0, 0, 0, 0, 0};
    int n;
    const uint32_t t0 = mftb_lo();
    int st = esp_cmd(id, tur, 6, g_buf, sizeof(g_buf), &n);
    /* a first TEST UNIT READY may report the reset unit attention: retry once */
    if(st == 2) {
      st = esp_cmd(id, tur, 6, g_buf, sizeof(g_buf), &n);
    }
    stamp();
    puts_("esp tur id ");
    putdec(static_cast<uint32_t>(id));
    puts_(st == -1 ? ": no target" : st < 0 ? ": error" : ": status ");
    if(st >= 0) {
      puthex(static_cast<uint32_t>(st), 2);
    }
    puts_(" tb ");
    putdec(mftb_lo() - t0);
    result(st != -2);
    if(st == 0 and disk < 0) {
      disk = id;
    }
  }
  if(disk < 0) {
    stamp();
    puts_("esp: no disk found");
    result(false);
    return;
  }
  int n;
  const uint8_t inq[6] = {0x12, 0, 0, 0, 36, 0};
  int st = esp_cmd(disk, inq, 6, g_buf, sizeof(g_buf), &n);
  stamp();
  puts_("esp inquiry: status ");
  puthex(static_cast<uint32_t>(st & 0xff), 2);
  puts_(" n=");
  putdec(static_cast<uint32_t>(n));
  puts_(" vendor/product '");
  for(int i = 8; i < 32 and i < n; i++) {
    putc_(g_buf[i] >= 0x20 and g_buf[i] < 0x7f ? static_cast<char>(g_buf[i]) : '.');
  }
  puts_("'");
  result(st == 0 and n == 36);
  const uint8_t cap[10] = {0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0};
  st = esp_cmd(disk, cap, 10, g_buf, sizeof(g_buf), &n);
  const uint32_t last = (static_cast<uint32_t>(g_buf[0]) << 24) | (g_buf[1] << 16) | (g_buf[2] << 8) | g_buf[3];
  const uint32_t bsize = (static_cast<uint32_t>(g_buf[4]) << 24) | (g_buf[5] << 16) | (g_buf[6] << 8) | g_buf[7];
  stamp();
  puts_("esp read capacity: status ");
  puthex(static_cast<uint32_t>(st & 0xff), 2);
  puts_(" last_lba ");
  putdec(last);
  puts_(" block ");
  putdec(bsize);
  result(st == 0 and n == 8 and bsize == 512);
  for(unsigned k = 0; k < sizeof(EXPECT) / sizeof(EXPECT[0]); k++) {
    const expect_t &x = EXPECT[k];
    const int reps = (x.lba == 16 and x.nblk == 8) ? 20 : 1;
    int bad = 0;
    for(int r = 0; r < reps; r++) {
      const uint8_t rd[10] = {0x28, 0, static_cast<uint8_t>(x.lba >> 24), static_cast<uint8_t>(x.lba >> 16),
			      static_cast<uint8_t>(x.lba >> 8), static_cast<uint8_t>(x.lba), 0, 0,
			      static_cast<uint8_t>(x.nblk), 0};
      const uint32_t t0 = mftb_lo();
      st = esp_cmd(disk, rd, 10, g_buf, sizeof(g_buf), &n);
      const uint32_t h = fnv1a(g_buf, static_cast<int>(512 * x.nblk));
      const bool ok = st == 0 and n == static_cast<int>(512 * x.nblk) and h == x.fnv;
      if(not ok) {
	bad++;
      }
      if(not ok or reps == 1 or r == 0) {
	stamp();
	puts_("esp read lba ");
	putdec(x.lba);
	puts_(" x");
	putdec(x.nblk);
	puts_(" rep ");
	putdec(static_cast<uint32_t>(r));
	puts_(": status ");
	puthex(static_cast<uint32_t>(st & 0xff), 2);
	puts_(" n=");
	putdec(static_cast<uint32_t>(n));
	puts_(" fnv=");
	puthex(h, 8);
	puts_(ok ? " (expected)" : " expected ");
	if(not ok) {
	  puthex(x.fnv, 8);
	}
	puts_(" tb ");
	putdec(mftb_lo() - t0);
	result(ok);
      }
      if(not ok and x.lba == 16 and x.nblk == 8 and n == 4096) {
	puts_("  bad 64B lines:");
	for(int l = 0; l < 64; l++) {
	  if(fnv1a(g_buf + 64 * l, 64) != EXPECT_LINES_16x8[l]) {
	    puts_(" ");
	    putdec(static_cast<uint32_t>(l));
	  }
	}
	puts_("\n  line 0..3 words:");
	for(int w = 0; w < 64; w += 4) {
	  puts_(" ");
	  puthex((static_cast<uint32_t>(g_buf[w]) << 24) | (g_buf[w + 1] << 16) | (g_buf[w + 2] << 8) | g_buf[w + 3], 8);
	}
	puts_("\n");
      }
    }
    if(reps > 1) {
      stamp();
      puts_("esp read lba 16 x8: ");
      putdec(static_cast<uint32_t>(bad));
      puts_(" of ");
      putdec(static_cast<uint32_t>(reps));
      puts_(" bad");
      result(bad == 0);
    }
  }
}

extern "C" void scsiex_main() {
  /* map Grand Central's 128KB at GC_BASE (BAR 0), enable memory decode */
  pci_cfg_write(GC_IDSEL, 0x10, GC_BASE);
  pci_cfg_write(GC_IDSEL, 0x04, 0x0002);
  stamp();
  puts_("scsiex: console up\n");
  test_via_rate();
  test_esp();
  puts_("SCSIEX DONE pass=");
  putdec(static_cast<uint32_t>(g_pass));
  puts_(" fail=");
  putdec(static_cast<uint32_t>(g_fail));
  puts_("\n");
}

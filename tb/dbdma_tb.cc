/* dbdma_tb.cc: dbdma_engine.sv under powermac-sim's dbdma_rtl.hh against the
 * reference engine (mac_dbdma.cc): random descriptor programs, device progress
 * and register writes go to both; after each, the guest's memory, the channel
 * registers, the interrupt events and the device's byte stream must match.
 *   dbdma_tb [SEED [PROGRAMS]] */
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <algorithm>
#include <random>
#include "Vdbdma_engine.h"
#include "verilated.h"
#include <deque>
#include <functional>
#include <map>
#include <string>
#include <vector>
#include "interpret.hh"
#define private public   /* the interrupt controller's latches */
#include "mac_board.hh"
#undef private
#include "mac_scsi.hh"
#include "dbdma_rtl.hh"

static const uint32_t DESC = 0x10000, BUF = 0x20000, BUF_SZ = 0x28000, LO = DESC, HI = BUF + BUF_SZ;
static const uint32_t CFG_ADDR = 0xf2800000u;   /* Bandit's CONFIG_ADDR: a register quad's target */

/* the device: moves up to budget bytes; both copies see the same budgets */
struct dev_t2 : public mac_dma_dev_t {
  uint32_t budget = 0, seq = 0;
  uint64_t hash = 0;
  int xfer_from(uint8_t *buf, int len) override {
    const int n = std::min<uint32_t>(len, budget);
    for(int i = 0; i < n; i++) {
      buf[i] = static_cast<uint8_t>((seq * 0x9e3779b1u) >> 24);
      ++seq;
    }
    budget -= n;
    return n;
  }
  int xfer_to(uint8_t *buf, int len) override {
    const int n = std::min<uint32_t>(len, budget);
    for(int i = 0; i < n; i++) {
      hash = hash * 1099511628211ull + buf[i] + 1;
    }
    budget -= n;
    return n;
  }
};

static std::mt19937 rng;
static uint32_t rnd(uint32_t n) {
  return rng() % n;
}
static sparse_mem *m_ref, *m_rtl;
static uint8_t *stg;
static Vdbdma_engine *tb;
static uint64_t n_cyc = 0;
static int mem_wait = -1;

static uint8_t *pa_byte(uint32_t a) {
  if((a - 0x1e000000u) < (16u << 20)) {
    return stg + (a - 0x1e000000u);
  }
  return m_rtl->mem + a;
}
static void clock_tb() {
  tb->clk = 0;
  tb->mem_rsp_valid = 0;
  tb->eval();
  if(tb->mem_req_valid and (mem_wait < 0)) {
    mem_wait = rnd(4);
  }
  else if(mem_wait == 0) {
    const uint32_t la = static_cast<uint32_t>(tb->mem_req_addr);
    uint8_t *ld = reinterpret_cast<uint8_t*>(tb->mem_rsp_load_data);
    const uint8_t *st = reinterpret_cast<const uint8_t*>(tb->mem_req_store_data);
    if((la & 15) or not tb->mem_req_valid) {
      fprintf(stdout, "FAIL: bad request at %08x\n", la);
      exit(1);
    }
    for(uint32_t i = 0; i < 16; i++) {
      if(tb->mem_req_opcode == 7) {
	if((tb->mem_req_mask >> i) & 1) {
	  *pa_byte(la + i) = st[i];
	}
      }
      else {
	ld[i] = *pa_byte(la + i);
      }
    }
    tb->mem_rsp_valid = 1;
    mem_wait = -1;
  }
  else if(mem_wait > 0) {
    --mem_wait;
  }
  tb->eval();
  tb->clk = 1;
  tb->eval();
  ++n_cyc;
}

static void wr32le(uint32_t a, uint32_t v) {
  for(sparse_mem *m : {m_ref, m_rtl}) {
    memcpy(m->mem + a, &v, 4);
  }
}

int main(int argc, char *argv[]) {
  const uint32_t seed = (argc > 1) ? atoi(argv[1]) : 1, n_prog = (argc > 2) ? atoi(argv[2]) : 3000;
  rng.seed(seed);
  m_ref = new sparse_mem();
  m_rtl = new sparse_mem();
  stg = new uint8_t[16u << 20]();
  state_t *s0 = new state_t(*m_ref), *s1 = new state_t(*m_rtl);
  mac_board_t *b0 = new mac_board_t(s0), *b1 = new mac_board_t(s1);
  b0->ram_size = b1->ram_size = 0x10000000u;
  for(uint32_t a = 0xffc00000u; a < 0xffc10000u; a++) {
    m_ref->mem[a] = m_rtl->mem[0x10000000u + (a - 0xffc00000u)] = static_cast<uint8_t>(rng());
  }
  dev_t2 d0, d1;
  mac_dbdma_t ref(b0, 1u);
  ref.dev = &d0;
  tb = new Vdbdma_engine;
  dbdma_hw_t hw;
  hw.in = stg + 0x800000;
  hw.out = stg + 0xc00000;
  hw.cmd = [](uint32_t d, uint32_t c) {
    tb->cmd_data = d;
    tb->cmd = c;
  };
  hw.stat = [](int i) -> uint32_t {
    return (i == 0) ? tb->stat0 : (i == 1) ? tb->stat1 : (i == 2) ? tb->stat2 : (i == 3) ? tb->stat3 :
      (i == 4) ? tb->stat4 : tb->stat5;
  };
  dbdma_rtl_t rtl(b1, &d1, 1u, hw);
  tb->reset = 1;
  for(int i = 0; i < 4; i++) {
    clock_tb();
  }
  tb->reset = 0;
  uint64_t n_stim = 0, n_desc = 0, n_irq = 0, n_stall = 0, n_quad = 0;
  (void)n_stall;
  std::string last;
  std::deque<std::string> hist;
  auto settle_check = [&]() {
    uint32_t guard = 0;
    while(rtl.busy()) {
      rtl.step();
      clock_tb();
      if(++guard > 20000000) {
	printf("FAIL: the engine never blocks (seed %u, after %s)\n", seed, last.c_str());
	exit(1);
      }
    }
    for(state_t *s : {s0, s1}) {
      s->icnt += 2;
      s->board = nullptr;
    }
    b0->after_insn(true, false);
    b1->after_insn(true, false);
    b0->after_insn(true, false);
    b1->after_insn(true, false);
    ++n_stim;
    bool ok = true;
    for(uint32_t off : {0x00, 0x04, 0x0c, 0x10, 0x14, 0x18}) {
      for(uint32_t size : {4, 2, 1}) {
	const uint32_t o = off + ((size == 4) ? 0 : (rnd(4) & ~(size - 1)));
	const uint32_t a = ref.reg_read(o, size), b = rtl.reg_read(o, size);
	if(a != b) {
	  printf("FAIL: register %02x size %u: ref %08x rtl %08x\n", o, size, a, b);
	  ok = false;
	}
      }
    }
    if(memcmp(m_ref->mem + LO, m_rtl->mem + LO, HI - LO) != 0) {
      uint32_t a = LO;
      while(m_ref->mem[a] == m_rtl->mem[a]) {
	++a;
      }
      printf("FAIL: memory at %08x: ref %02x rtl %02x\n", a, m_ref->mem[a], m_rtl->mem[a]);
      ok = false;
    }
    if((d0.hash != d1.hash) or (d0.seq != d1.seq) or (d0.budget != d1.budget)) {
      printf("FAIL: the device: in %u/%u budget %u/%u out %s\n", d0.seq, d1.seq, d0.budget, d1.budget,
	     (d0.hash == d1.hash) ? "same" : "differs");
      ok = false;
    }
    if(b0->gc_events_dbg() != b1->gc_events_dbg()) {
      printf("FAIL: interrupt events: ref %08x rtl %08x\n", b0->gc_events_dbg(), b1->gc_events_dbg());
      ok = false;
    }
    if(ref.dma_is_ready() != rtl.dma_is_ready()) {
      printf("FAIL: dma_is_ready: ref %d rtl %d\n", ref.dma_is_ready(), rtl.dma_is_ready());
      ok = false;
    }
    if(not ok) {
      printf("  seed %u, stimulus %llu: %s\n", seed, static_cast<unsigned long long>(n_stim), last.c_str());
      for(const std::string &h : hist) {
	printf("   %s\n", h.c_str());
      }
      for(uint32_t i = 0; i < 13; i++) {
	uint32_t w[8];
	memcpy(w, m_ref->mem + DESC + 16 * i, 16);
	memcpy(w + 4, m_rtl->mem + DESC + 16 * i, 16);
	printf("   %05x: %08x %08x %08x %08x | %08x %08x %08x %08x\n", DESC + 16 * i, w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7]);
      }
      exit(1);
    }
    char h[128];
    snprintf(h, sizeof(h), "%-24s stat %08x ptr %08x", last.c_str(), __builtin_bswap32(ref.reg_read(4, 4)), __builtin_bswap32(ref.reg_read(0xc, 4)));
    hist.push_back(h);
    if(hist.size() > 12) {
      hist.pop_front();
    }
    if(b0->gc_events_dbg() & 1) {
      ++n_irq;
      for(mac_board_t *b : {b0, b1}) {
	b->gc_int_levels = 0;
	b->gc_int_events = 0;
      }
    }
  };
  auto reg = [&](uint32_t off, uint32_t v) {
    char t[64];
    snprintf(t, sizeof(t), "reg %02x = %08x", off, v);
    last = t;
    ref.reg_write(off, 4, __builtin_bswap32(v));
    rtl.reg_write(off, 4, __builtin_bswap32(v));
    settle_check();
  };
  auto kick = [&](uint32_t budget) {
    last = "kick " + std::to_string(budget);
    d0.budget = d1.budget = budget;
    if(ref.dma_is_ready()) {
      ref.xfer_retry();
      rtl.xfer_retry();
    }
    settle_check();
    d0.budget = d1.budget = 0;
  };

  for(uint32_t p = 0; p < n_prog; p++) {
    const uint32_t nd = 1 + rnd(12);
    const bool big = rnd(100) == 0;
    for(uint32_t i = 0; i < nd; i++) {
      uint32_t cmd = rnd(7), len = rnd(8) ? rnd(200) : rnd(3000), a = BUF + rnd(BUF_SZ - 0x18000), bits = 0;
      if(big and (i == 0)) {
	cmd = rnd(4);
	len = 65535 - rnd(3);
      }
      if((cmd < 2) and (rnd(16) == 0)) {
	a = 0xfff00000u + rnd(0x8000);   /* OUTPUT from a ROM mirror */
      }
      if(cmd == 4 or cmd == 5) {
	len = rnd(8);
	if(rnd(3) == 0) {
	  a = CFG_ADDR;
	  len = 4;
	  ++n_quad;
	}
      }
      bits |= rnd(4) << 4;
      bits |= (rnd(3) == 0) ? (rnd(4) << 2) : 0;
      if((cmd < 4) and len and (rnd(5) == 0)) {
	bits |= 1 + rnd(2);              /* (an unconditional wait never ends) */
      }
      const uint32_t d = DESC + 16 * i;
      wr32le(d, len | (bits << 16) | (cmd << 28));
      wr32le(d + 4, a);
      /* a branch goes forward, to the STOP at most */
      wr32le(d + 8, (cmd == 5) ? rng() : (DESC + 16 * (i + 1 + rnd(nd - i))));
      wr32le(d + 12, rng());
      if((cmd == 5) and (bits & 0xc)) {
	wr32le(d, len | ((bits & ~0xcu) << 16) | (cmd << 28));   /* it would branch to the loaded value */
      }
      if(cmd == 4) {
	wr32le(d, len | ((bits & ~0xcu) << 16) | (cmd << 28));
	wr32le(d + 8, rng());
      }
      ++n_desc;
    }
    wr32le(DESC + 16 * nd, 0x70000000u);
    if(rnd(40) == 0) {
      wr32le(DESC + 16 * nd, 0xb0000000u);   /* an unknown command: DEAD */
    }
    for(uint32_t r : {0x10, 0x14, 0x18}) {
      if(rnd(2)) {
	reg(r, ((1u << rnd(8)) << 16) | rnd(256));
      }
    }
    reg(0x0c, DESC);
    if(rnd(4) == 0) {
      d0.budget = d1.budget = rnd(500);      /* the device already has some */
    }
    reg(0x00, rnd(8) ? 0x80008000u : 0xc0008000u);
    d0.budget = d1.budget = 0;
    for(uint32_t k = 0; k < 400; k++) {
      const uint32_t st = __builtin_bswap32(ref.reg_read(4, 4));
      if(not (st & 0x400u) and not (st & 0x4000u)) {
	break;
      }
      const uint32_t r = rnd(100);
      if(r < 60) {
	kick(rnd(3) ? (1 + rnd(400)) : (big ? 70000 : rnd(4000)));
      }
      else if(r < 80) {
	const uint8_t v = static_cast<uint8_t>(rnd(256));
	last = "set_stat " + std::to_string(v);
	ref.set_stat(v);
	rtl.set_stat(v);
	settle_check();
	++n_stall;
      }
      else if(r < 88) {
	reg(0x00, ((1 + rnd(255)) << 16) | rnd(256));   /* s7-s0 */
      }
      else if(r < 91) {
	reg(0x00, 0x20002000u);                /* FLUSH */
      }
      else if(r < 94) {
	reg(0x00, 0x40004000u);                /* PAUSE */
      }
      else if(r < 97) {
	reg(0x00, 0x40000000u);                /* resume */
      }
      else if(r < 98) {
	/* WAKE; not while paused: the reference then goes on with whatever
	 * transfer a stopped command left (DBDMA_RTL_PLAN.md, row 9) */
	if(not (st & 0x4000u)) {
	  reg(0x00, 0x10001000u);
	}
      }
      else if(r < 99) {
	reg(0x0c, DESC + 16 * rnd(nd));        /* ignored while active */
      }
      else {
	reg(0x00, 0x80000000u);                /* stop */
      }
    }
    if(rnd(3)) {
      reg(0x00, 0xa0000000u);
    }
    reg(0x00, 0xffff0000u);
  }
  printf("PASS: seed %u, %u programs, %llu descriptors, %llu stimuli, %llu interrupts, %llu register quads, %llu bytes in, %llu cycles\n",
	 seed, n_prog, static_cast<unsigned long long>(n_desc), static_cast<unsigned long long>(n_stim),
	 static_cast<unsigned long long>(n_irq), static_cast<unsigned long long>(n_quad),
	 static_cast<unsigned long long>(d1.seq), static_cast<unsigned long long>(n_cyc));
  return 0;
}

/* gc_tb.cc: gc_intc.sv under powermac-sim's gc_rtl.hh against the reference, the
 * board model's interrupt controller (mac_board.cc): random levels from the
 * ARM and from the RTL devices, register accesses of every size through the
 * board (the window's way) and 4-byte ones at the SoC's port, also in the same
 * cycle.  Every cycle the state and the interrupt pin must match, and every
 * load its value.
 *   gc_tb [SEED [CYCLES]] */
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <algorithm>
#include <deque>
#include <functional>
#include <map>
#include <random>
#include <string>
#include <utility>
#include <vector>
#include "Vgc_intc.h"
#include "verilated.h"
#include "interpret.hh"
#define private public
#include "mac_board.hh"
#undef private
#include "gc_rtl.hh"

static const uint32_t GC = 0xf3000000u;
static std::mt19937 rng;
static uint32_t rnd(uint32_t n) {
  return rng() % n;
}
static Vgc_intc *tb;
static state_t *s0, *s1;
static mac_board_t *b0, *b1;
static std::deque<std::pair<uint32_t, uint32_t>> ops;   /* (data, cmd) on their way */
static std::deque<std::pair<uint32_t, bool>> want;      /* levels given to gc_rtl, not yet sent */
static bool dma = false, live = false;
static uint64_t cyc = 0, n_irq = 0, n_cpu = 0, n_win = 0, n_lvl = 0, n_same = 0, n_late = 0;
static uint32_t seed = 1;

static void fail(const char *what, uint32_t a, uint32_t b) {
  printf("FAIL: %s: ref %08x rtl %08x (seed %u, cycle %llu)\n", what, a, b, seed, static_cast<unsigned long long>(cyc));
  exit(1);
}
/* the reference does what the ARM's operation says */
static void ref_op(uint32_t data, uint32_t cmd) {
  switch(cmd & 0xff)
    {
    case gc_rtl_t::OP_RAISE: b0->gc_irq(data, true); break;
    case gc_rtl_t::OP_DROP: b0->gc_irq(data, false); break;
    case gc_rtl_t::OP_MASK: b0->st(GC + 0x24, 4, __builtin_bswap32(data)); break;
    case gc_rtl_t::OP_CLEAR: b0->st(GC + 0x28, 4, __builtin_bswap32(data)); break;
    default: abort();
    }
}
struct cpu_t {
  bool v = false, st = false;
  uint32_t regno = 0, data = 0, exp = 0;
};
static cpu_t c1, c2;   /* a cycle after sel (it acts), and the next (done) */

/* a cycle: at most one ARM operation, a pulse per RTL device, one CPU access */
static void cycle(uint32_t raise, uint32_t drop, const cpu_t &cpu) {
  tb->clk = 0;
  const bool arm = not ops.empty();
  if(arm) {
    tb->cmd_data = ops.front().first;
    tb->cmd = ops.front().second;
  }
  tb->raise = raise;
  tb->drop = drop;
  tb->sel = cpu.v;
  tb->store = cpu.st;
  tb->regno = cpu.regno;
  tb->wdata = cpu.data;
  tb->eval();
  /* a load sees the state before the cycle's operations */
  if(c1.v and not c1.st) {
    c1.exp = __builtin_bswap32(static_cast<uint32_t>(b0->ld(GC + 0x20 + 4 * c1.regno, 4)));
  }
  if(arm) {
    ref_op(ops.front().first, ops.front().second);
    ops.pop_front();
  }
  for(uint32_t b = 1; b != 0; b <<= 1) {
    if((raise | drop) & b) {
      b0->gc_irq(b, (raise & b) != 0);
    }
  }
  if(c1.v and c1.st) {
    b0->st(GC + 0x20 + 4 * c1.regno, 4, __builtin_bswap32(c1.data));
  }
  n_same += (arm + (raise != 0) + (drop != 0) + c1.v) > 1;
  tb->clk = 1;
  tb->eval();
  ++cyc;
  c2 = c1;
  c1 = cpu;
  if(tb->done != c2.v) {
    fail("done", c2.v, tb->done);
  }
  if(c2.v and not c2.st and (tb->rdata != c2.exp)) {
    fail("the CPU's load", c2.exp, tb->rdata);
  }
  if(b0->gc_int_events != tb->events) {
    fail("events", b0->gc_int_events, tb->events);
  }
  if(b0->gc_int_mask != tb->mask) {
    fail("mask", b0->gc_int_mask, tb->mask);
  }
  if(b0->gc_int_levels != tb->levels) {
    fail("levels", b0->gc_int_levels, tb->levels);
  }
  if(s0->ext_int != static_cast<bool>(tb->irq)) {
    fail("the interrupt", s0->ext_int, tb->irq);
  }
  n_irq += tb->irq;
}
static void idle() {
  cycle(0, 0, cpu_t());
}
static void drain() {
  while(not ops.empty() or c1.v or c2.v) {
    idle();
  }
}
static uint32_t rnd_bits() {
  static const uint32_t B[] = {0, 1, 2, 3, 0xa, 0xc, 0xd, 0xf, 0x10, 0x12, 0x13, 0x1a};
  uint32_t v = 0;
  for(uint32_t i = rnd(5); i != 0; i--) {
    v |= 1u << B[rnd(12)];
  }
  return (rnd(3) == 0) ? ~v : (rnd(4) == 0) ? rng() : v;
}

int main(int argc, char *argv[]) {
  seed = (argc > 1) ? atoi(argv[1]) : 1;
  const uint64_t n_cyc = (argc > 2) ? strtoull(argv[2], nullptr, 0) : 3000000;
  rng.seed(seed);
  s0 = new state_t(*new sparse_mem());
  s1 = new state_t(*new sparse_mem());
  b0 = new mac_board_t(s0);
  b1 = new mac_board_t(s1);
  b0->gc_base = b1->gc_base = GC;
  tb = new Vgc_intc;
  tb->reset = 1;
  for(int i = 0; i < 4; i++) {
    tb->clk = 0;
    tb->eval();
    tb->clk = 1;
    tb->eval();
  }
  tb->reset = 0;
  /* a handoff (--ff): the state goes over as it is */
  b1->gc_int_levels = b0->gc_int_levels = rnd_bits();
  b1->gc_int_events = b0->gc_int_events = rnd_bits();
  b1->gc_int_mask = b0->gc_int_mask = rnd_bits();
  b0->gc_signal_cpu_int();
  gc_hw_t hw;
  uint32_t base = 0;
  hw.cmd = [](uint32_t d, uint32_t c) {
    const uint32_t o = c & 0xff;
    if(live and (o <= gc_rtl_t::OP_DROP)) {
      /* the queue: no raise passes the DMA, and no level an earlier one of its bit */
      const bool level = (o == gc_rtl_t::OP_RAISE);
      if(level and dma) {
	fail("a raise before its DMA", 0, d);
      }
      auto it = std::find_if(want.begin(), want.end(), [d](const std::pair<uint32_t, bool> &w) {
	  return w.first == d;
	});
      if((it == want.end()) or (it->second != level)) {
	fail("a level out of order", 0, d);
      }
      n_late += (it != want.begin());
      want.erase(it);
    }
    ops.push_back({d, c});
  };
  hw.stat = [](int i) -> uint32_t {
    return (i == 0) ? tb->events : (i == 1) ? tb->mask : tb->levels;
  };
  hw.base = [&base](uint32_t b) {
    base = b;
  };
  hw.dma_pending = []() {
    return dma;
  };
  {
    /* gc_intc_rtl's own operations, not mirrored in the reference */
    b1->gc_intc_rtl(hw);
    while(not ops.empty()) {
      tb->clk = 0;
      tb->cmd_data = ops.front().first;
      tb->cmd = ops.front().second;
      tb->eval();
      tb->clk = 1;
      tb->eval();
      ops.pop_front();
    }
    if(base != GC) {
      fail("handoff: base", GC, base);
    }
  }
  live = true;
  idle();
  while(cyc < n_cyc) {
    const uint32_t r = rnd(100);
    if(r < 4) {
      dma = not dma;
    }
    if(not dma) {
      b1->gc_rtl->flush();
      if(not want.empty()) {
	fail("levels left after a flush", 0, want.front().first);
      }
    }
    if((r < 40) and (ops.size() < 4)) {
      const uint32_t bit = 1u << ((rnd(2) == 0) ? 0xc + rnd(2) : rnd(21));
      const bool level = rnd(2);
      ++n_lvl;
      want.push_back({bit, level});
      b1->gc_irq(bit, level);
    }
    if((r >= 90) and not dma) {
      /* a window record: served once every earlier one has landed */
      drain();
      const uint32_t size = 1u << rnd(4);
      const uint32_t a = GC + 0x20 + (rnd(4) ? (4 * rnd(4)) & ~(size - 1) : rnd(16) & ~(size - 1));
      const bool valid = ((a & 3) == 0);
      ++n_win;
      if(not valid) {
	continue;
      }
      if(rnd(2)) {
	const uint64_t x = b0->ld(a, size), y = b1->ld(a, size);
	if(x != y) {
	  fail("a window load", static_cast<uint32_t>(x), static_cast<uint32_t>(y));
	}
      }
      else {
	const uint32_t lo = __builtin_bswap32(rnd_bits()), hi = __builtin_bswap32(rnd_bits());
	b1->st(a, size, (static_cast<uint64_t>(hi) << 32) | lo);
	/* (the reference follows the operations; size 1 and 2 values in them) */
	while(not ops.empty()) {
	  idle();
	}
      }
      continue;
    }
    cpu_t c;
    if((r >= 50) and (r < 80) and not c1.v and not c2.v) {
      c.v = true;
      c.st = rnd(2);
      c.regno = rnd(4);
      c.data = rnd_bits();
      ++n_cpu;
    }
    /* the DMA channel's pulse, and the 53C94's level: one edge or the other */
    const uint32_t edge = (rnd(6) == 0) ? 0x1000u : 0;
    const bool up = rnd(2);
    cycle(((rnd(8) == 0) ? 1u : 0u) | (up ? edge : 0), up ? 0 : edge, c);
  }
  printf("PASS: seed %u, %llu cycles, %llu levels (%llu passed a waiting one), %llu window accesses, %llu CPU accesses, %llu cycles with two or more, pin up %llu\n",
	 seed, static_cast<unsigned long long>(cyc), static_cast<unsigned long long>(n_lvl),
	 static_cast<unsigned long long>(n_late), static_cast<unsigned long long>(n_win),
	 static_cast<unsigned long long>(n_cpu), static_cast<unsigned long long>(n_same),
	 static_cast<unsigned long long>(n_irq));
  return 0;
}

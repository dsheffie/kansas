/* scsi_tb.cc: curio_scsi.sv (the 53C94, its DBDMA channel and their registers)
 * under powermac-sim's scsi_rtl.hh against the C++ model, mac_53c94.cc on
 * mac_dbdma.cc.  Random driver traffic goes to both, against two copies of
 * targets that behave at random but alike (chunked data either way, short
 * transfers, long messages, late phases, leaving the bus early).  After each
 * step, once both have settled, the chip's and the channel's registers, the
 * FIFO, guest memory, the interrupt and what the targets saw must match.
 *   scsi_tb [SEED [STEPS]] */
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <algorithm>
#include <deque>
#include <functional>
#include <map>
#include <random>
#include <string>
#include <vector>
#include "Vcurio_scsi.h"
#include "Vcurio_scsi___024root.h"
#include "verilated.h"
#include "interpret.hh"
#define private public   /* both models' state is compared */
#include "mac_board.hh"
#include "mac_scsi.hh"
#include "mac_53c94.hh"
#include "scsi_rtl.hh"
#undef private

static const uint32_t DESC = 0x10000, BUF = 0x20000, BUF_SZ = 0x20000, LO = DESC, HI = BUF + BUF_SZ + 0x1000;
static const uint64_t NS_PER_CYC = 10;

static std::mt19937 rng;
static uint32_t rnd(uint32_t n) {
  return rng() % n;
}

/* ---- a target: what it does comes from its own generator, so both copies agree ---- */
class tb_target_t : public scsi_phys_dev_t {
public:
  tb_target_t(mac_board_t *b, int id, uint32_t seed) : scsi_phys_dev_t(b, id), g(seed), seed(seed) {}
  uint64_t hash = 14695981039346656037ull;
  uint64_t n_cmds = 0, n_left = 0, n_late = 0;

  /* a message or CDB of any content: the length is the chip's rule */
  int xfer_data() override {
    static const int cdb_len[8] = {6, 10, 10, 6, 6, 12, 6, 6};
    uint8_t b[16] = {0};
    const int p = bus->current_phase();
    if(not bus->pull_data(initiator_id, b, 1)) {
      return 0;
    }
    int n = 1;
    if(p == PH_COMMAND) {
      n = cdb_len[b[0] >> 5];
    }
    else if(b[0] == 1) {
      (void)bus->pull_data(initiator_id, b + 1, 1);
      fold(b[1]);
      n = std::min(2 + b[1], 16);
      if(n > 2) {
	(void)bus->pull_data(initiator_id, b + 2, n - 2);
      }
    }
    else if((b[0] >> 4) == 2) {
      n = 2;
    }
    if((p == PH_COMMAND or b[0] != 1) and n > 1) {
      (void)bus->pull_data(initiator_id, b + 1, n - 1);
    }
    for(int i = 0; i < n; i++) {
      fold(b[i]);
    }
    if(p == PH_COMMAND) {
      next_step();
    }
    return 0;
  }
  void process_command() override {
    n_cmds++;
    const uint32_t kind = r(8);
    total = r(6) ? r(80) : r(20) ? r(3000) : 70000 + r(5000);
    total = (kind == 0) ? 0 : total;
    leave = r(10) == 0;
    status = static_cast<uint8_t>(g());
    msg_len = r(4) ? 1 : 1 + r(5);
    go = (total == 0) ? PH_STATUS : (kind & 1) ? PH_DATA_IN : PH_DATA_OUT;
    if(r(16) == 0) {
      go = PH_MESSAGE_IN;
    }
    if(r(4) == 0) {   /* it thinks first */
      n_late++;
      board->add_oneshot(late, 200 + r(60000), [this]() {
	  start();
	});
      return;
    }
    start();
  }
  void next_step() override {
    switch(bus->current_phase())
      {
      case PH_DATA_IN:
      case PH_DATA_OUT:
	if(leave) {
	  n_left++;
	  free_bus();
	}
	else {
	  switch_phase(PH_STATUS);
	}
	break;
      case PH_STATUS:
	to_message();
	break;
      case PH_MESSAGE_IN:
	if(data_size == 0) {
	  if(r(8) == 0) {
	    switch_phase(PH_COMMAND);   /* the next one (a linked command) */
	  }
	  else {
	    free_bus();
	  }
	}
	break;
      case PH_MESSAGE_OUT:
	if(r(12) == 0) {
	  to_message();
	}
	else {
	  switch_phase(PH_COMMAND);
	}
	break;
      case PH_COMMAND:
	process_command();
	break;
      default:
	break;
      }
  }
  bool read_more_data(int *dsize, uint8_t **dptr) override {
    if(total == 0) {
      return false;
    }
    chunk_in();
    *dsize = xfer_len;
    *dptr = buf;
    return true;
  }
  bool write_more_data(int *dsize, uint8_t **dptr) override {
    took();
    if(total == 0) {
      return false;
    }
    xfer_len = chunk();
    *dsize = xfer_len;
    *dptr = buf;
    return true;
  }
  void notify(int notif, int param) override {
    if(notif == BUS_PHASE_CHANGE and param == PH_RESET) {
      if(late.active) {
	board->cancel_timer(late);
      }
      /* the RTL's target does not get the bytes of the chunk a reset cuts off
       * (DBDMA_RTL_PLAN.md 2c): start afresh, alike */
      g.seed(seed + ++n_resets);
      hash = 0;
      total = 0;
    }
    scsi_phys_dev_t::notify(notif, param);
  }
  mac_timer_t late;

private:
  std::mt19937 g;
  uint32_t seed, n_resets = 0;
  uint8_t buf[70000 + 5000] = {0};
  int total = 0, msg_len = 1, go = 0;
  bool leave = false;
  uint32_t r(uint32_t n) {
    return g() % n;
  }
  void fold(uint8_t b) {
    hash = (hash ^ b) * 1099511628211ull;
  }
  int chunk() {
    const int n = r(3) ? total : 1 + static_cast<int>(r(total));
    total -= n;
    return n;
  }
  void chunk_in() {
    xfer_len = chunk();
    for(int i = 0; i < xfer_len; i++) {
      buf[i] = static_cast<uint8_t>(g());
    }
  }
  void took() {
    for(int i = 0; i < xfer_len; i++) {
      fold(buf[i]);
    }
    fold(0x55);
  }
  void start() {
    buf_ptr = buf;
    if(go == PH_DATA_IN) {
      chunk_in();
    }
    else if(go == PH_DATA_OUT) {
      xfer_len = chunk();
    }
    if(go == PH_MESSAGE_IN) {
      to_message();
    }
    else {
      switch_phase(go);
    }
  }
  void to_message() {
    for(int i = 0; i < 8; i++) {
      msg_buf[i] = static_cast<uint8_t>(g());
    }
    switch_phase(PH_MESSAGE_IN);
    data_ptr = msg_buf;
    data_size = msg_len;
  }
  void free_bus() {
    bus->release_ctrl_lines(scsi_id);
    switch_phase(PH_BUS_FREE);
  }
};

/* ---- the RTL ---- */
static Vcurio_scsi *tb;
static sparse_mem *m_ref, *m_rtl;
static uint8_t *stg;
static uint64_t n_cyc = 0, n_retry = 0, n_full = 0;
static int mem_wait = -1, mem_max = 4;
static uint64_t n_dreq_diff = 0, n_at_irq = 0;
static uint8_t at_irq[HI - LO];
static uint64_t irq_cyc = 0;
static bool irq_was = false, at_irq_v = false;
static uint32_t dma_irqs = 0;
#define CHIP(x) (tb->rootp->curio_scsi__DOT__u_chip__DOT__##x)
#define ENG(x) (tb->rootp->curio_scsi__DOT__u_dbdma__DOT__##x)

static uint8_t *pa_byte(uint32_t a) {
  return ((a - 0x1e000000u) < (16u << 20)) ? (stg + (a - 0x1e000000u)) : (m_rtl->mem + a);
}
static void fail(const char *why);
static void clock_tb() {
  tb->clk = 0;
  tb->mem_rsp_valid = 0;
  tb->eval();
  if(tb->mem_req_valid and (mem_wait < 0)) {
    mem_wait = rnd(mem_max);
  }
  else if(mem_wait == 0) {
    const uint32_t la = static_cast<uint32_t>(tb->mem_req_addr);
    uint8_t *ld = reinterpret_cast<uint8_t*>(tb->mem_rsp_load_data);
    const uint8_t *st = reinterpret_cast<const uint8_t*>(tb->mem_req_store_data);
    if((la & 15) or not tb->mem_req_valid) {
      fail("a memory request was dropped or misaligned");
    }
    for(uint32_t i = 0; i < 16; i++) {
      if(tb->mem_req_opcode != 7) {
	ld[i] = *pa_byte(la + i);
      }
      else if((tb->mem_req_mask >> i) & 1) {
	*pa_byte(la + i) = st[i];
      }
    }
    tb->mem_rsp_valid = 1;
    mem_wait = -1;
  }
  else if(mem_wait > 0) {
    --mem_wait;
  }
  tb->eval();
  dma_irqs += tb->dma_irq;
  if(tb->scsi_irq and not irq_was) {
    /* what the CPU finds in memory when the interrupt comes */
    memcpy(at_irq, m_rtl->mem + LO, HI - LO);
    at_irq_v = true;
  }
  if(tb->scsi_irq and not irq_was) {
    irq_cyc = n_cyc;
  }
  irq_was = tb->scsi_irq != 0;
  tb->clk = 1;
  tb->eval();
  ++n_cyc;
}

/* ---- both sides ---- */
static state_t *s0, *s1;
static mac_board_t *b0, *b1;
static scsi_bus_t *bus0, *bus1;
static ncr53c94_t *ref;
static mac_dbdma_t *ch;
static scsi_rtl_t *rtl;
static tb_target_t *t0[3], *t1[3];
static std::deque<std::string> hist;
static uint32_t g_seed = 0;
static uint64_t g_step = 0;

static void note(const char *fmt, uint32_t a = 0, uint32_t b = 0) {
  char t[128];
  snprintf(t, sizeof(t), fmt, a, b);
  hist.push_back(t);
  if(hist.size() > 40) {
    hist.pop_front();
  }
}
static void dump() {
  printf("  ref: state %d init %d ncmd %d cmd %02x nfifo %d tc %06x st %02x is %02x seq %d/%d dir %d ph %d atn %d\n", ref->state,
	 ref->initiator, ref->n_command, ref->command[0], ref->n_fifo, ref->tcounter & 0xffffff, ref->status, ref->istatus,
	 ref->seq, ref->seq_held, ref->dma_dir, ref->live_phase(), bus0->test_ctrl_lines(SCSI_CTRL_ATN) != 0);
  printf("  rtl: state %d init %d ncmd %d cmd %02x nfifo %d tc %06x tc0 %d is %02x seq %d/%d dir %d ph %d atn %d bsy %d ask %d op %d avail %d pos %d tmr %d eng %d\n",
	 CHIP(r_state), CHIP(r_init), CHIP(r_ncmd), CHIP(r_cmd0), CHIP(r_nfifo), CHIP(r_tcounter) & 0xffffff, CHIP(r_tc0),
	 CHIP(r_istatus), CHIP(r_seqst), CHIP(r_seqh), CHIP(r_dir), CHIP(r_ph), CHIP(r_atn), CHIP(r_bsy), CHIP(r_ask), CHIP(r_op),
	 CHIP(r_avail), CHIP(r_pos), CHIP(r_tmr), ENG(r_state));
  printf("  channel: ref stat %04x ptr %08x len %x moved %x; rtl stat %04x ptr %08x len %x res %x\n", ch->regs().stat,
	 ch->regs().cmd_ptr, ch->len, ch->done, ENG(r_stat), ENG(r_ptr), ENG(r_len), ENG(r_res));
}
static void fail(const char *why) {
  printf("FAIL: %s (seed %u, step %llu)\n", why, g_seed, static_cast<unsigned long long>(g_step));
  dump();
  for(uint32_t d = ch->regs().cmd_ptr - 96; d < ch->regs().cmd_ptr + 32 and d >= DESC; d += 16) {
    uint32_t w[4];
    memcpy(w, m_ref->mem + d, 16);
    printf("  descriptor %05x: %08x %08x %08x %08x\n", d, w[0], w[1], w[2], w[3]);
  }
  for(const std::string &h : hist) {
    printf("   %s\n", h.c_str());
  }
  exit(1);
}

/* the board's timers, up to the time t */
static void timers(mac_board_t *b, state_t *s, uint64_t t) {
  for(;;) {
    uint64_t due = ~0ull;
    for(const mac_timer_t *q : b->queue) {
      due = std::min(due, q->timeout);
    }
    if(due > t) {
      break;
    }
    s->icnt = std::max<uint64_t>(s->icnt, (due + 15) >> 4);
    b->exec_timer = true;
    b->after_insn(true, false);
  }
  s->icnt = std::max<uint64_t>(s->icnt, t >> 4);
}
static uint64_t next_due(const mac_board_t *b) {
  uint64_t due = ~0ull;
  for(const mac_timer_t *q : b->queue) {
    due = std::min(due, q->timeout);
  }
  return due;
}

static bool arm_slow = false;
static void arm_poll() {
  if(arm_slow and rnd(40)) {
    return;
  }
  (void)rtl->target();
  rtl->step();
}
static void run_rtl() {
  uint64_t guard = 0;
  std::vector<uint32_t> last;
  uint32_t still = 0;
  while(still < (arm_slow ? 1200u : 80u)) {   /* (it polls one cycle in 40) */
    arm_poll();
    clock_tb();
    timers(b1, s1, n_cyc * NS_PER_CYC);
    std::vector<uint32_t> now = {CHIP(r_state), CHIP(r_tmr), CHIP(r_nfifo), CHIP(r_pos), CHIP(r_tcounter), CHIP(r_ask), CHIP(r_seq),
				 CHIP(r_ncmd), CHIP(r_fresh), CHIP(r_lwr), CHIP(r_lrd), ENG(r_state), ENG(r_len), ENG(r_ptr), tb->ack, tb->mem_req_valid};
    const bool arm_idle = not rtl->busy() and not (rtl->pending and (next_due(b1) != ~0ull)) and
      ((CHIP(r_ask) != 2) or rtl->pending);
    still = ((now == last) and arm_idle and (next_due(b1) == ~0ull)) ? (still + 1) : 0;
    last = now;
    if(++guard > 60000000) {
      fail("the RTL never settles");
    }
  }
}
static void run_ref() {
  uint64_t guard = 0;
  while(next_due(b0) != ~0ull) {
    timers(b0, s0, next_due(b0));
    if((ref->state == ncr53c94_t::ARB_WAIT_FREE) and (++guard > 20)) {
      break;   /* the bus is held: it polls for ever */
    }
  }
}

static void compare() {
  if(at_irq_v and memcmp(at_irq, m_rtl->mem + LO, HI - LO)) {
    fail("the interrupt came before the data");
  }
  n_at_irq += at_irq_v;
  at_irq_v = false;
  if((ref->tcounter & 0xffffffu) != (CHIP(r_tcounter) & 0xffffffu)) {
    fail("transfer counter");
  }
  if(((ref->status & 0x10) != 0) != (CHIP(r_tc0) != 0) or ((ref->status & 0x40) != 0) != (CHIP(r_gross) != 0)) {
    fail("status");
  }
  if(ref->istatus != CHIP(r_istatus)) {
    fail("interrupt status");
  }
  if(ref->irq != (tb->scsi_irq != 0)) {
    fail("interrupt");
  }
  if(ref->seq != CHIP(r_seqst) or ref->seq_held != CHIP(r_seqh)) {
    fail("sequence step");
  }
  if(ref->n_fifo != CHIP(r_nfifo) or memcmp(ref->fifo, &CHIP(r_fifo), ref->n_fifo)) {
    const uint8_t *f = reinterpret_cast<const uint8_t*>(&CHIP(r_fifo));
    for(int i = 0; i < ref->n_fifo; i++) {
      printf("FIFO %d: ref %02x rtl %02x\n", i, ref->fifo[i], f[i]);
    }
    fail("FIFO");
  }
  if(ref->n_command != CHIP(r_ncmd) or ref->initiator != (CHIP(r_init) != 0)) {
    fail("command queue, or connected");
  }
  if(ref->live_phase() != CHIP(r_ph) or ref->latched != (CHIP(r_latched) != 0) or
     (ref->latched and ref->phase_latch != CHIP(r_phlatch))) {
    fail("phase");
  }
  if(ref->drq != (CHIP(drq) != 0)) {
    fail("DREQ");
  }
  if(ch->regs().stat != ENG(r_stat) or ch->regs().cmd_ptr != ENG(r_ptr) or (ch->is_active() and ch->len != ENG(r_len))) {
    fail("DMA channel");
  }
  /* DREQ (bit 5) in a written xferStatus: the model sets it on an edge only, and
   * sees the FIFO fill at once where the RTL fills a byte at a time */
  for(uint32_t d = DESC; d < BUF; d += 16) {
    if((m_ref->mem[d + 14] ^ m_rtl->mem[d + 14]) == 0x20) {
      m_rtl->mem[d + 14] = m_ref->mem[d + 14];
      n_dreq_diff++;
    }
  }
  if(memcmp(m_ref->mem + LO, m_rtl->mem + LO, HI - LO) != 0) {
    uint32_t a = LO;
    while(m_ref->mem[a] == m_rtl->mem[a]) {
      ++a;
    }
    printf("memory at %08x: ref %02x rtl %02x\n", a, m_ref->mem[a], m_rtl->mem[a]);
    for(uint32_t d = (a & ~15u) - 32; a < BUF and d <= (a & ~15u) + 32; d += 16) {
      uint32_t w[8];
      memcpy(w, m_ref->mem + d, 16);
      memcpy(w + 4, m_rtl->mem + d, 16);
      printf("descriptor %05x: %08x %08x %08x %08x | %08x %08x %08x %08x\n", d, w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7]);
    }
    fail("memory");
  }
  if(b0->snd_out_dma->regs().branch_select != b1->snd_out_dma->regs().branch_select) {
    fail("a register quad");
  }
  const bool irq0 = (b0->gc_int_events & 1) != 0;
  if(irq0 != (dma_irqs != 0)) {
    fail("the channel's interrupt");
  }
  b0->gc_int_events = 0;
  b0->gc_int_levels &= ~1u;
  dma_irqs = 0;
}

/* a target takes its bytes a chunk at a time from the RTL: compared when nobody
 * is connected */
static void compare_targets() {
  if(bus0->current_phase() != PH_BUS_FREE) {
    return;
  }
  for(int i = 0; i < 3; i++) {
    if(t0[i]->hash != t1[i]->hash or t0[i]->n_cmds != t1[i]->n_cmds) {
      fail("what a target saw");
    }
  }
}
static void settle() {
  run_ref();
  run_rtl();
  compare();
  compare_targets();
}

/* ---- the guest's accesses: straight in, or by the ARM as if the window had them ---- */
static uint32_t cpu(bool store, bool chip, uint32_t reg, uint32_t v) {
  for(uint32_t tries = 0; ; tries++) {
    tb->eval();
    const bool direct = not rtl->busy() and (rnd(4) != 0);
    if(store and not (direct and tb->room)) {
      n_full += direct;
      if(chip) {
	rtl->write(reg, v);
      }
      else {
	rtl->reg_write(reg, 4, __builtin_bswap32(v));
      }
      return 0;
    }
    if(not store and not direct) {
      while(not rtl->quiet()) {   /* (the window's load is NACKed meanwhile) */
	arm_poll();
	clock_tb();
      }
      rtl->prepare(chip ? (0xc0u | reg) : (0x40u | (reg & 0x1c)));
      while(rtl->busy()) {
	arm_poll();
	clock_tb();
      }
      return chip ? rtl->read(reg) : __builtin_bswap32(rtl->reg_read(reg, 4));
    }
    tb->sel = 1;
    tb->store = store;
    tb->chip = chip;
    tb->snd = 0;
    tb->regno = reg;
    tb->wdata = v;
    clock_tb();
    tb->sel = 0;
    tb->eval();
    uint32_t n = 0;
    while(not tb->done) {
      clock_tb();
      if(++n > 4) {
	fail("a direct access waits");
      }
    }
    if(store or not tb->retry) {
      return tb->rdata;
    }
    ++n_retry;
    for(uint32_t i = 0; i < 10; i++) {
      arm_poll();
      clock_tb();
    }
    if(tries > 1000000) {
      fail("a load is retried for ever");
    }
  }
}
static bool burst = false;
static void st(uint32_t reg, uint8_t v) {
  note("w %x %02x", reg, v);
  ref->write(reg, v);
  (void)cpu(true, true, reg, v);
  if(not burst) {
    settle();
  }
}
static uint8_t ld(uint32_t reg) {
  const uint8_t a = ref->read(reg);
  const uint8_t b = static_cast<uint8_t>(cpu(false, true, reg, 0));
  note("r %x %02x", reg, a);
  if(a != b) {
    printf("register %x: ref %02x rtl %02x\n", reg, a, b);
    fail("a load's value");
  }
  settle();
  return a;
}
static void chst(uint32_t off, uint32_t v) {
  note("ch %02x %08x", off, v);
  ch->reg_write(off, 4, __builtin_bswap32(v));
  /* DREQ is a level in the RTL; the model shows its edges, so a write that
   * clears the bit would hide it */
  ch->set_stat(static_cast<uint8_t>(ref->drq << 5));
  (void)cpu(true, false, off, v);
  if(not burst) {
    settle();
  }
}
static void chld(uint32_t off) {
  const uint32_t a = __builtin_bswap32(ch->reg_read(off, 4)), b = cpu(false, false, off, 0);
  if(a != b) {
    printf("channel register %x: ref %08x rtl %08x\n", off, a, b);
    fail("a load's value");
  }
}

static void wr32le(uint32_t a, uint32_t v) {
  for(sparse_mem *m : {m_ref, m_rtl}) {
    memcpy(m->mem + a, &v, 4);
  }
}
/* a channel program of n bytes in pieces, and start it */
static uint64_t n_prog = 0, n_quad = 0;
static void program(bool to_dev, uint32_t n) {
  const uint32_t nd = 1 + rnd(4);
  uint32_t d = DESC + 16 * rnd(64), left = n;
  chst(0x00, 0xffff0000u);
  const uint32_t d0 = d;
  for(uint32_t i = 0; i < nd; i++) {
    const uint32_t k = (i + 1 == nd) ? left : rnd(left + 1);
    const bool last = (i + 1 == nd);
    if(rnd(6) == 0) {
      /* a device register: the sound channel's BranchSelect, or memory */
      const uint32_t sz = 1u << rnd(3), a = rnd(3) ? 0xf3008814u : (BUF + (rnd(BUF_SZ - 4) & ~3u));
      wr32le(d, ((rnd(2) ? 4u : 5u) << 28) | (rnd(2) ? (3u << 20) : 0u) | ((a >= 0xf3000000u) ? 4u : sz));
      wr32le(d + 4, a);
      wr32le(d + 8, rng());
      wr32le(d + 12, 0);
      d += 16;
      n_quad++;
    }
    wr32le(d, k | ((to_dev ? 0u : 2u) + (last ? 1u : 0u)) << 28 | (rnd(3) ? 0u : (3u << 20)));
    wr32le(d + 4, BUF + rnd(BUF_SZ - std::min(k, BUF_SZ - 1)));
    wr32le(d + 8, 0);
    wr32le(d + 12, rng());
    left -= k;
    d += 16;
  }
  wr32le(d, 0x70000000u);
  chst(0x0c, d0);
  chst(0x00, 0x80008000u);
  n_prog++;
}

static uint64_t n_cmd[128] = {0}, n_timeouts = 0, n_overlap = 0;
static void command(uint8_t c) {
  /* A command given with an interrupt unread loses its place in the command
   * register when that is read, and a second one would start on top of it: the chip
   * does not define the result.  Only the resets do that here. */
  if((ref->state != ncr53c94_t::IDLE) and (ref->n_command == 0) and ((c & 0x7e) != 0x02)) {
    ++n_overlap;
    return;
  }
  const bool sel = ((c & 0x7f) >= 0x41) and ((c & 0x7f) <= 0x46) and ((c & 0x7e) != 0x44) and not ref->initiator and
    not ref->irq and (ref->n_command == 0) and not ref->need_nop and (bus0->current_phase() == PH_BUS_FREE) and
    (bus0->devices[ref->dest_id] == nullptr);
  const uint64_t t0 = n_cyc;
  n_cmd[c & 0x7f]++;
  st(3, c);
  if(sel) {
    /* nobody there: the timeout (1/256 of it here), and 4.8 us of arbitration */
    const uint64_t to = ref->sel_timeout ? 128ull * ref->sel_timeout * (ref->clock_conv ? ref->clock_conv : 8) : 97656;
    const uint64_t dt = irq_cyc - t0;
    if(dt < to + 480 or dt > to + 480 + 400 + 64 * mem_max) {
      printf("select timeout: %llu cycles, expected %llu\n", static_cast<unsigned long long>(dt), static_cast<unsigned long long>(to + 480));
      fail("the select timeout");
    }
    n_timeouts++;
  }
}
static void set_count(uint32_t n) {
  burst = rnd(2) != 0;
  st(0, n & 0xff);
  burst = false;
  st(1, (n >> 8) & 0xff);
  if(ref->config2 & 0x40) {
    st(0xe, n >> 16);
  }
}
static void fill(uint32_t n, bool msg) {
  for(uint32_t i = 0; i < n and ref->n_fifo < 16; i++) {
    uint8_t v = static_cast<uint8_t>(rng());
    if(msg and i == 0) {
      v = rnd(6) ? (0x80 | rnd(8)) : rnd(2) ? 1 : 0x20;
    }
    else if(msg and i == 1 and rnd(2)) {
      v = rnd(5);
    }
    /* (a command that is waiting for these takes the first at once: that race
     * is the driver's) */
    burst = (rnd(2) != 0) and (ref->state == ncr53c94_t::IDLE);
    st(2, v);
  }
  burst = false;
  settle();
}

static uint64_t n_ph[8] = {0};
static void step() {
  const uint32_t r = rnd(1000);
  if(ref->irq and r < 900) {
    if(rnd(2)) {
      (void)ld(4);
    }
    if(rnd(3) == 0) {
      (void)ld(6);
    }
    if(rnd(4) == 0) {
      (void)ld(7);
    }
    (void)ld(5);
    return;
  }
  if(r < 4) {
    command(CHIP(r_bsy) and rnd(2) ? 0x83 : 0x03);   /* reset the bus */
    return;
  }
  if(r < 7) {
    command(0x02);
    if(rnd(2)) {
      command(0x10);   /* ignored: no NOP yet */
    }
    command(0x00);
    st(8, 7 | (rnd(3) ? 0 : 0x40));
    st(0xb, rnd(2) ? 0x40 : 0);
    return;
  }
  if(r < 20) {
    static const uint8_t any[] = {0x00, 0x80, 0x01, 0x44, 0x45, 0x20, 0x7f, 0x1a, 0x1b, 0x10, 0x11, 0x12, 0x41, 0x18};
    command(any[rnd(sizeof(any))]);
    if(rnd(3) == 0) {
      command(any[rnd(sizeof(any))]);   /* queued behind it */
    }
    if(rnd(8) == 0) {
      command(any[rnd(sizeof(any))]);   /* one too many */
    }
    return;
  }
  if(r < 60) {
    static const uint8_t regs[] = {0, 1, 2, 3, 4, 6, 7, 8, 0xb, 0xc, 0xd, 0xe};
    (void)ld(regs[rnd(sizeof(regs))]);
    chld(rnd(2) ? 4 : 0xc);
    return;
  }
  if(r < 75) {
    st(rnd(2) ? 0xc : 0xd, static_cast<uint8_t>(rng()));
    chst(0x00, 0x80000000u);   /* stop the channel */
    return;
  }
  if(r < 85) {
    chst(0x00, 0x20002000u);   /* FLUSH */
    return;
  }
  if(r < 125 and ref->state == ncr53c94_t::IDLE) {
    /* stores back to back, the engine's among them, then a load behind them */
    burst = true;
    const uint32_t n = 2 + rnd(14);
    for(uint32_t i = 0; i < n; i++) {
      if(rnd(2)) {
	chst(0x10 + 4 * rnd(3), rng());
      }
      else if(rnd(3) == 0) {
	chst(0x00, 0x20002000u);
      }
      else if(rnd(3) == 0) {
	chst(0x0c, DESC + 16 * rnd(64));
	chst(0x00, 0xffff0000u);
      }
      else {
	st(0xc + rnd(2), static_cast<uint8_t>(rng()));
      }
    }
    burst = false;
    if(rnd(2)) {
      chld(0x10 + 4 * rnd(3));
    }
    chld(rnd(2) ? 4 : 0xc);
    (void)ld(0xc + rnd(2));
    return;
  }
  const bool busy = ref->state != ncr53c94_t::IDLE;
  if(busy) {
    /* waiting for something: data, room, a program, or the reset that frees it */
    if(r < 400) {
      fill(1 + rnd(8), false);
    }
    else if(r < 600 and ref->n_fifo) {
      (void)ld(2);
    }
    else if(r < 950) {
      program(ref->dma_dir != ncr53c94_t::DMA_IN, 1 + (rnd(4) ? rnd(64) : rnd(9000)));
    }
    else {
      command(0x03);
    }
    return;
  }
  if(not ref->initiator) {
    if(ref->n_command) {
      return;
    }
    if(rnd(3) and ref->n_fifo) {
      command(0x01);
    }
    if(rnd(4) == 0) {
      st(5, rnd(4));
      st(9, rnd(8));
    }
    st(4, rnd(8) ? rnd(3) : 3 + rnd(4));
    static const uint8_t sel[] = {0x41, 0x42, 0x42, 0x43, 0x46};
    uint8_t c = sel[rnd(sizeof(sel))];
    const uint32_t n_msg = (c == 0x41) ? 0 : (c == 0x46) ? 3 : 1;
    const uint32_t n = (c == 0x43 and rnd(2)) ? 1 : n_msg + (rnd(5) ? 6 : rnd(13));
    if(rnd(3) == 0) {
      const uint32_t a = BUF + rnd(0x1000), d = DESC + 16 * rnd(64);
      for(uint32_t i = 0; i < n + 4; i++) {
	const uint8_t v = static_cast<uint8_t>((i < n_msg) ? (0x80 | rng()) : rng());
	m_ref->mem[a + i] = m_rtl->mem[a + i] = v;
      }
      chst(0x00, 0xffff0000u);
      wr32le(d, 0x10000000u | (n + rnd(5)));
      wr32le(d + 4, a);
      wr32le(d + 16, 0x70000000u);
      chst(0x0c, d);
      set_count(n);
      const bool first = rnd(2) != 0;
      if(first) {
	chst(0x00, 0x80008000u);
      }
      command(c | 0x80);
      if(not first and ref->state != ncr53c94_t::IDLE) {
	chst(0x00, 0x80008000u);
      }
    }
    else {
      fill(n, n_msg != 0);
      command(c);
    }
    return;
  }
  /* connected: what the phase asks for, mostly */
  const int ph = ref->live_phase();
  n_ph[ph]++;
  const uint32_t k = rnd(100);
  if(k < 3) {
    command(rnd(2) ? 0x1a : 0x1b);
    return;
  }
  if(k < 15) {   /* pad, in whatever phase */
    const bool dma = rnd(2) != 0;
    if(dma) {
      set_count(1 + (rnd(3) ? rnd(40) : rnd(3000)));
    }
    command(dma ? 0x98 : 0x18);
    return;
  }
  if((ph == 7 and k < 60) or k < 18) {
    command(0x12);
    return;
  }
  if((ph == 3 and k < 80) or k < 21) {
    const bool dma = rnd(3) == 0;
    if(dma) {
      set_count(2 + rnd(3));
      program(false, 1 + rnd(4));
    }
    else if(rnd(8)) {
      command(0x01);
    }
    command(dma ? 0x91 : 0x11);
    return;
  }
  if(rnd(5)) {
    const uint32_t n = (rnd(5) == 0) ? 1 + rnd(70000) : 1 + rnd(120);
    const bool in = (ph & 1) != (rnd(20) == 0);
    set_count(n);
    if(rnd(8)) {
      program(not in, std::min<uint32_t>(rnd(3) ? n : 1 + rnd(n + 40), 60000));
    }
    command(0x90);
  }
  else {
    if((ph & 1) == 0 and rnd(6)) {
      fill(1 + rnd(16), ph == 6);
    }
    command(0x10);
  }
}

int main(int argc, char *argv[]) {
  setvbuf(stdout, nullptr, _IOLBF, 0);
  g_seed = (argc > 1) ? atoi(argv[1]) : 1;
  const uint64_t n_steps = (argc > 2) ? atoll(argv[2]) : 20000;
  rng.seed(g_seed);
  mem_max = 1 + (g_seed % 4) * 12;
  arm_slow = (g_seed % 3) == 0;
  m_ref = new sparse_mem();
  m_rtl = new sparse_mem();
  stg = new uint8_t[16u << 20]();
  s0 = new state_t(*m_ref);
  s1 = new state_t(*m_rtl);
  b0 = new mac_board_t(s0);
  b1 = new mac_board_t(s1);
  b0->ram_size = b1->ram_size = 0x10000000u;
  b0->gc_base = b1->gc_base = 0xf3000000u;
  b0->queue.clear();   /* the other devices' timers */
  b1->queue.clear();
  for(uint32_t a = LO; a < HI; a++) {
    m_ref->mem[a] = m_rtl->mem[a] = static_cast<uint8_t>(rng());
  }
  bus0 = new scsi_bus_t();
  bus1 = new scsi_bus_t();
  bus0->trace_frozen = bus1->trace_frozen = true;   /* (no dump at a bus reset) */
  for(int i = 0; i < 3; i++) {
    const uint32_t sd = rng();
    t0[i] = new tb_target_t(b0, i, sd);
    t1[i] = new tb_target_t(b1, i, sd);
    bus0->register_device(i, t0[i]);
    bus1->register_device(i, t1[i]);
  }
  ref = new ncr53c94_t(b0, bus0, 1u << 0x0c);
  ch = new mac_dbdma_t(b0, 1u);
  ch->dev = ref;
  ref->channel = ch;
  ref->drq_cb = [](uint8_t drq) {
    ch->set_stat(static_cast<uint8_t>((drq & 1) << 5));
  };
  tb = new Vcurio_scsi;
  tb->hw = 0;
  tb->reset = 1;
  for(int i = 0; i < 4; i++) {
    clock_tb();
  }
  tb->reset = 0;
  scsi_hw_t hw;
  hw.in = stg + 0x800000;
  hw.out = stg + 0xc00000;
  hw.cmd = [](uint32_t d, uint32_t c) {
    tb->cmd_data = d;
    tb->cmd = c;
  };
  hw.ack = []() -> uint32_t {
    return tb->ack;
  };
  hw.ack_data = []() -> uint32_t {
    return tb->ack_data;
  };
  hw.req = []() -> uint32_t {
    return tb->req;
  };
  hw.ans = [](uint32_t v) {
    tb->ans = v;
  };
  hw.ctl = [](uint32_t v) {
    tb->hw = (v >> 8) & 1;
    tb->present = v & 0xff;
  };
  hw.stat = [](int i) -> uint32_t {
    return (i == 0) ? tb->stat0 : (i == 1) ? tb->stat1 : (i == 4) ? tb->stat4 : (i == 5) ? tb->stat5 : 0;
  };
  rtl = new scsi_rtl_t(b1, bus1, hw, false);
  settle();
  for(g_step = 0; g_step < n_steps; g_step++) {
    step();
    settle();
  }
  uint64_t nc = 0, nl = 0, nt = 0;
  for(int i = 0; i < 3; i++) {
    nc += t0[i]->n_cmds;
    nl += t0[i]->n_left;
    nt += t0[i]->n_late;
  }
  printf("PASS: seed %u, %llu steps, %llu cycles; targets: %llu CDBs, %llu left mid transfer, %llu late; "
	 "%llu channel programs; %llu loads retried, %llu stores with the queue full\n", g_seed,
	 static_cast<unsigned long long>(n_steps), static_cast<unsigned long long>(n_cyc), static_cast<unsigned long long>(nc),
	 static_cast<unsigned long long>(nl), static_cast<unsigned long long>(nt), static_cast<unsigned long long>(n_prog),
	 static_cast<unsigned long long>(n_retry), static_cast<unsigned long long>(n_full));
  printf("  commands:");
  for(int i = 0; i < 128; i++) {
    if(n_cmd[i]) {
      printf(" %02x:%llu", i, static_cast<unsigned long long>(n_cmd[i]));
    }
  }
  printf("\n  %llu overlapping commands left out; %llu select timeouts; memory checked at %llu interrupts",
	 static_cast<unsigned long long>(n_overlap), static_cast<unsigned long long>(n_timeouts),
	 static_cast<unsigned long long>(n_at_irq));
  printf("; %llu of %llu quads to a device register", static_cast<unsigned long long>(rtl->n_quads),
	 static_cast<unsigned long long>(n_quad));
  printf("\n  connected, by phase:");
  for(int i = 0; i < 8; i++) {
    printf(" %d:%llu", i, static_cast<unsigned long long>(n_ph[i]));
  }
  printf("\n");
  return 0;
}

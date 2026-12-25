/* kansas_arm.cc -- the ARM side of Kansas (the somerset Power Mac 8600 SoC) on
 * the Ultra96-v2: the Mac (--mac, below) or its Linux bring-up (plan A, -f):
 * the minimal board.
 *
 * The PL runs kansas_soc (the somerset core and its caches, ip_hdl's wrapper);
 * every access outside RAM, the ROM and the VRAM is a record in the window's
 * ring (arm_window.sv), served here by sysboard_t (sysboard.hh: the 16550 and
 * sim-control) through win_service.h -- the same code kansas_core --sys runs
 * in co-sim.
 *
 * DRAM (the 496 MB the kernel reserves; base = S00 write 0x06, mask = 0x08):
 *   0x00000000  guest RAM, pa = offset (256 MB); the kernel's ELF at its paddrs
 *   0x10000000  the ROM image (kansas_soc ROM_DDR, pa 0xffc00000 + 4 MB):
 *               here only the reset stub (sysboard_reset_stub) at the reset
 *               vector, pa 0xfff00100 = ROM_DDR + 0x300100
 *   0x1e000000  the window's staging region
 *
 * Boot (as kansas_core -s -f KERNEL): the core resets as the Mac's (MSR[IP],
 * pc 0xfff00100), runs the stub, which rfi's to the kernel's entry in real
 * mode with the vectors at 0.  Guest memory is big-endian: byte i of DDR is
 * guest byte i.  The console: the 16550's transmit goes to stdout, receive
 * polls stdin (raw).  A store to sim-control (poweroff) ends the run.
 *
 * --mac ROM: the Mac (as kansas_core --mac): mac_board_t, somerset's board
 * model, serves the window, as in co-sim, with these differences:
 *   - its guest memory (state_t's sparse_mem) is the DRAM: RAM at pa 0 and the
 *     ROM at pa 0xffc00000 are mappings of DDR 0 and ROM_DDR, and Control's
 *     VRAM (mac_board_t::use_vram) is VRAM_DDR, which the core's lane 0 serves;
 *   - its time is the wall clock (16 ns per "instruction", s->icnt), not the
 *     instructions retired: the core keeps its own timebase and decrementer;
 *   - DMA (top.cc's coherence, done synchronously): a write to RAM is queued
 *     per 16-byte line and, after the record that caused it is answered, each
 *     line is snooped out of the core's caches (arm_snoop.sv, WBINV), written
 *     to DDR and snooped again (a copy the core fetched meanwhile); a read
 *     waits until its lines have been snooped.  A snoop waits for the L2, which
 *     cannot take it while the core waits on a held window load: that load is
 *     NACKed (win_nack_held), and re-issued by the L2 after the snoop.  A
 *     device's interrupt is raised (gc_rtl.hh) only once the queue is empty;
 *   - --display: the screen and ADB input on an X display (x_display.cc,
 *     kansas_vnc.sh).  The mouse is steered closed loop on the Mac's RawMouse
 *     (0x82c), which the ARM re-reads from DDR after snooping its line every
 *     MOUSE_SNOOP_NS. */
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <csignal>
#include <iostream>
#include <string>
#include <vector>
#include <fcntl.h>
#include <termios.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <deque>
#include <map>
#include <set>
#include <boost/program_options.hpp>
#ifdef KANSAS_F2
#include "f2_pci.hh"
#else
#include "driver.hh"
#endif
#include "sysboard.hh"
#include "win_service.h"
#include "dbdma_rtl.hh"
#include "gc_rtl.hh"
#include "scsi_rtl.hh"
#include "interpret.hh"
#include "mac_board.hh"
#include "x_display.hh"

namespace po = boost::program_options;

/* S00_AXI registers (Kodiak's map; the Kansas meanings in ip_hdl/axi_is_the_worst_v1_0.v) */
enum {
  REG_CONTROL0 = 0x00, REG_STATUS = 0x03, REG_CONTROL = 0x04, REG_RESUME_PC = 0x05,
  REG_BASE = 0x06, REG_LAST_PC = 0x07, REG_MAGIC = 0x08, REG_MASK = 0x08,
  REG_INSNS = 0x28, REG_CYCLE_LO = 0x2a, REG_CYCLE_HI = 0x2b,
  REG_SNOOP_SEQ = 0x0d, REG_SNOOP_LINE = 0x0f,   /* write: arm_snoop line pa[35:4], then seq */
  REG_SNOOP_DONE = 0x30,   /* read : arm_snoop's done seq */
  REG_WIN_HELD = 0x21,     /* read : the window's held load, {pend, recno} */
  REG_EXT_IRQ = 0x2a,      /* write : [0] the board's interrupt output (--gc-model) */
  REG_GC_BASE = 0x1a,      /* write : Grand Central's BAR 0 (0 = unset) */
  REG_GC_DATA = 0x1b, REG_GC_CMD = 0x1c,   /* write : its interrupt controller (gc_rtl.hh) */
  REG_GC_STAT = 0x31,      /* read : its events; 0x32 mask, 0x33 levels */
  REG_VRAM_WIDE = 0x35,    /* write : [0] Control's wide mode */
  REG_VRAM_BASE = 0x36,    /* write : Control's BAR 2 (0 = unset) */
  REG_DMA_CMD = 0x37, REG_DMA_DATA = 0x38,   /* write : Curio's DBDMA engine (dbdma_rtl.hh), or its
					      * SCSI's register path (scsi_rtl.hh) */
  REG_SCSI_CTL = 0x18, REG_SCSI_ANS = 0x19,   /* write : {sound out is the PL's, the 53C94 is the PL's, IDs}; the targets' answer */
  REG_SND_STAT = 0x25,     /* read : sound out (gc_sound.sv): {capture bytes written[31:4], rate code, a quad was asked for} */
  REG_SCSI_REQ = 0x35, REG_SCSI_ACK = 0x24, REG_SCSI_ACK_DATA = 0x3e,   /* read (the ack one bit up) */
};
static const uint32_t CTRL_RESET = 1u << 0, CTRL_RESUME = 1u << 1;
/* --bp-fault (ENABLE_DEBUG_WATCHPOINT + ENABLE_PC_TRACE bits only): bp_enable and
 * bp_fault_only freeze retirement on a fault at slv_reg9's pc, which also stops the
 * retire ring, so it holds the instructions leading up to the fault. */
static const uint32_t CTRL_BP_ENABLE = 1u << 17, CTRL_BP_FAULT_ONLY = 1u << 19;
static const uint32_t REG_BP_PC = 0x09, REG_RT_INDEX = 0x17, REG_RT_DATA = 0x18, REG_RT_STATUS = 0x19;
static const uint32_t RT_SLOTS = 1024;   /* LG_RTRACE_ENTRIES=10 in the trace build */
static const uint32_t STATUS_READY = 1u << 0;   /* ready_for_resume */
static const uint32_t MAGIC = 0x7370696d;
static const uint64_t DRAM_SIZE = 496ULL << 20;   /* reserved by the kernel: never past it */
static const uint32_t RAM_SIZE = 0x10000000u;     /* machine.vh PPC_RAM_TOP */
static const uint32_t ROM_DDR = 0x10000000u;      /* kansas_soc ROM_DDR */
static const uint32_t RESET_PC = 0xfff00100u;
static const uint32_t ROM_PA = 0xffc00000u, ROM_SIZE = 4u << 20;
static const uint32_t VRAM_DDR = 0x18000000u;     /* kansas_soc VRAM_DDR */
static const uint32_t RAW_MOUSE_LINE = 0x820u;    /* the Mac's RawMouse, 0x82c */
static const uint64_t MOUSE_SNOOP_NS = 5000000;
static uint64_t g_mouse_snoop_ns = MOUSE_SNOOP_NS;   /* --mouse-snoop-ms */

static Driver *g_d = nullptr;
/* read : the DBDMA engine's stat0 .. stat5 */
static const uint32_t REG_DMA_STAT[6] = {0x22, 0x23, 0x38, 0x39, 0x3c, 0x3d};
static sysboard_t g_sysb;
static volatile sig_atomic_t g_stop = 0;
static win_svc_t g_win;
/* --mac */
static state_t *g_s = nullptr;
static mac_board_t *g_mac = nullptr;
static uint32_t g_snoop_seq = 0;
static uint64_t g_snoops = 0, g_out_snoops = 0;
static bool g_steer = false;   /* --display or --input: the mouse is steered */
/* --display: RawMouse is snooped every --mouse-snoop-ms only while a move from
 * the display is being followed, and every MOUSE_IDLE_NS otherwise.  Each snoop
 * holds up the core (a held load is NACKed), and on F2 its handshake is PCIe
 * round trips: snooping every 5 ms throughout stalled the Mac's boot.  A move is
 * followed until the cursor has sat on the target for MOUSE_SETTLE snoops in a
 * row: ADB moves already sent can land after one on-target snoop, and stopping
 * there left the cursor overshot, with clicks landing off the pointer.  The idle
 * snoop catches what is left.  --input scripts snoop always. */
static const uint64_t MOUSE_IDLE_NS = 500000000ull;
static const int MOUSE_SETTLE = 6;
static bool g_display = false, g_mouse_follow = false, g_mouse_seen = false;   /* seen: a move has come */
static int g_mouse_settled = 0;
static uint64_t g_mouse_follow_end = 0;   /* follow fast at most MOUSE_FOLLOW_NS after a move */
static const uint64_t MOUSE_FOLLOW_NS = 2000000000ull;

static uint64_t mono_ns() {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return static_cast<uint64_t>(ts.tv_sec) * 1000000000ULL + static_cast<uint64_t>(ts.tv_nsec);
}

static void on_int(int) {
  g_stop = 1;
}

static void doorbell(void *ctx, uint32_t reg, uint32_t v) {
  (void)ctx;
  g_d->write32(reg, v);
}

static uint64_t read64(uint32_t lo_reg) {
  for(;;) {
    const uint32_t hi0 = g_d->read32(lo_reg + 1);
    const uint32_t lo = g_d->read32(lo_reg);
    const uint32_t hi1 = g_d->read32(lo_reg + 1);
    if(hi0 == hi1) {
      return (static_cast<uint64_t>(hi1) << 32) | lo;
    }
  }
}

/* one line out of the core's caches (WBINV), so DRAM holds its latest data */
static void snoop_line(uint32_t line) {
  win_wmb();
  g_d->write32(REG_SNOOP_LINE, line >> 4);
  g_d->write32(REG_SNOOP_SEQ, ++g_snoop_seq);
  while(g_d->read32(REG_SNOOP_DONE) != g_snoop_seq) {
    /* the L2 takes the snoop only while the core is not waiting on us */
    win_nack_held(&g_win, g_d->read32(REG_WIN_HELD));
  }
  win_rmb();
  ++g_snoops;
}

/* --dumpram's snoop, from the top of the main loop (no record in service): as
 * snoop_line, but it also serves the ring while it waits -- a load the core
 * retries after its NACK is held until the ring moves past the NACKed record */
static void dump_snoop_line(uint32_t line) {
  win_wmb();
  g_d->write32(REG_SNOOP_LINE, line >> 4);
  g_d->write32(REG_SNOOP_SEQ, ++g_snoop_seq);
  while(g_d->read32(REG_SNOOP_DONE) != g_snoop_seq) {
    win_nack_held(&g_win, g_d->read32(REG_WIN_HELD));
    win_service_one(&g_win);
  }
  win_rmb();
  ++g_snoops;
}

/* the board's DMA (top.cc's kansas_dma_wr / kansas_dma_rd_ready): a line with
 * no bytes is an outbound read's snoop */
struct dma_line_t {
  uint32_t line = 0;
  uint8_t data[16] = {0};
  uint16_t mask = 0;
};
static std::deque<dma_line_t> g_dma_lines;
static std::set<uint32_t> g_out_pending, g_out_clean;
static bool dma_rd_ready(uint32_t a, uint32_t len) {
  bool ready = true;
  for(uint32_t l = a & ~15u; l < a + len; l += 16) {
    if(g_out_clean.count(l)) {
      continue;
    }
    ready = false;
    if(not g_out_pending.count(l)) {
      dma_line_t d;
      d.line = l;
      g_dma_lines.push_back(d);
      g_out_pending.insert(l);
      ++g_out_snoops;
    }
  }
  if(ready) {
    for(uint32_t l = a & ~15u; l < a + len; l += 16) {
      g_out_clean.erase(l);
    }
  }
  return ready;
}
static void dma_wr(uint32_t a, uint8_t v) {
  if(g_dma_lines.empty() or (g_dma_lines.back().line != (a & ~15u))) {
    dma_line_t l;
    l.line = a & ~15u;
    g_dma_lines.push_back(l);
  }
  dma_line_t &l = g_dma_lines.back();
  l.data[a & 15] = v;
  l.mask |= static_cast<uint16_t>(1u << (a & 15));
}
/* land the queued DMA: never while a record is being served (its load may
 * hold the core, and only after its answer may the core see the data) */
/* --dma-check: each inbound line is snooped again DMA_CHECK_NS after it
 * landed and compared with what the DMA wrote.  Bytes back at their pre-DMA
 * values are a copy the snoops missed (a stale dirty line written back over
 * the DMA): reported.  Other differences are the guest's own stores: counted.
 * A line DMA'd again before its check is checked only for the later write. */
struct dma_chk_t {
  uint32_t line = 0;
  uint16_t mask = 0;
  uint8_t old[16] = {0}, data[16] = {0};
  uint64_t t = 0, seq = 0;
};
static const uint64_t DMA_CHECK_NS = 20000000;
static bool g_dma_check = false;
static std::deque<dma_chk_t> g_dma_chk;
static std::map<uint32_t, uint64_t> g_dma_chk_last;   /* line -> its latest seq */
static uint64_t g_dma_chk_seq = 0, g_dma_chk_n = 0, g_dma_chk_stale = 0, g_dma_chk_changed = 0;
static void dma_check(uint64_t now) {
  while(not g_dma_chk.empty() and (now - g_dma_chk.front().t >= DMA_CHECK_NS)) {
    const dma_chk_t &c = g_dma_chk.front();
    auto it = g_dma_chk_last.find(c.line);
    if(it->second == c.seq) {
      g_dma_chk_last.erase(it);
      snoop_line(c.line);
      const uint8_t *p = g_s->mem.mem + c.line;
      int n_old = 0, n_other = 0;
      for(uint32_t k = 0; k < 16; k++) {
	if(((c.mask >> k) & 1) and (p[k] != c.data[k])) {
	  if(p[k] == c.old[k]) {
	    n_old++;
	  }
	  else {
	    n_other++;
	  }
	}
      }
      g_dma_chk_n++;
      if((n_old != 0) and (n_other == 0)) {
	/* one line each, uncapped: runs are compared line by line (a revert in
	 * every run is the guest's own buffer reuse) */
	g_dma_chk_stale++;
	fprintf(stderr, "DMACHK %08x %llu ", c.line, static_cast<unsigned long long>((now - c.t) / 1000000));
	for(const uint8_t *v : {c.old, c.data, p}) {
	  for(uint32_t k = 0; k < 16; k++) {
	    fprintf(stderr, "%02x", v[k]);
	  }
	  fprintf(stderr, " ");
	}
	fprintf(stderr, "\n");
      }
      else if((n_old != 0) or (n_other != 0)) {
	g_dma_chk_changed++;
      }
    }
    g_dma_chk.pop_front();
  }
}

static void dma_drain() {
  while(not g_dma_lines.empty()) {
    const dma_line_t &l = g_dma_lines.front();
    snoop_line(l.line);
    if(l.mask != 0) {
      uint8_t *p = g_s->mem.mem + l.line;
      if(g_dma_check) {
	dma_chk_t c;
	c.line = l.line;
	c.mask = l.mask;
	memcpy(c.old, p, 16);
	memcpy(c.data, l.data, 16);
	c.t = mono_ns();
	c.seq = ++g_dma_chk_seq;
	g_dma_chk_last[c.line] = c.seq;
	g_dma_chk.push_back(c);
      }
      for(uint32_t k = 0; k < 16; k++) {
	if((l.mask >> k) & 1) {
	  p[k] = l.data[k];
	}
      }
      snoop_line(l.line);
    }
    if(g_out_pending.erase(l.line)) {
      g_out_clean.insert(l.line);
    }
    g_dma_lines.pop_front();
  }
}

/* Curio's DBDMA channel in the PL: run the engine's queued commands until it
 * is quiet, NACKing the core's held load for its snoops (as snoop_line).  Like
 * dma_drain, never while a record is being served */
static void dma_rtl_drain() {
  dbdma_rtl_t *r = g_mac->curio_rtl;
  if(r == nullptr) {
    return;
  }
  while(r->busy()) {
    r->step();
    if(r->busy()) {
      win_nack_held(&g_win, g_d->read32(REG_WIN_HELD));
    }
  }
}

/* a record's lanes are in address order; the board's values are big-endian
 * (top.cc's win_dev_read / win_dev_write) */
static uint64_t win_read(void *, uint64_t pa, uint32_t bytes) {
  const uint64_t v = g_mac ? g_mac->ld(static_cast<uint32_t>(pa), bytes) : g_sysb.ld(static_cast<uint32_t>(pa), bytes);
  uint64_t le = 0;
  for(uint32_t i = 0; i < bytes; i++) {
    le |= ((v >> (8 * (bytes - 1 - i))) & 0xff) << (8 * i);
  }
  return le;
}
static void win_write(void *, uint64_t pa, uint64_t v, uint32_t bytes) {
  uint64_t be = 0;
  for(uint32_t i = 0; i < bytes; i++) {
    be = (be << 8) | ((v >> (8 * i)) & 0xff);
  }
  if(g_mac) {
    g_mac->st(static_cast<uint32_t>(pa), bytes, be);
  }
  else {
    g_sysb.st(static_cast<uint32_t>(pa), bytes, be);
  }
}

static uint32_t be32(const uint8_t *p) {
  return (static_cast<uint32_t>(p[0]) << 24) | (static_cast<uint32_t>(p[1]) << 16) |
    (static_cast<uint32_t>(p[2]) << 8) | p[3];
}
static uint16_t be16(const uint8_t *p) {
  return static_cast<uint16_t>((p[0] << 8) | p[1]);
}

/* a big-endian ELF32 PowerPC executable's PT_LOAD segments into guest RAM
 * at their physical addresses (zero-filled to memsz) */
static bool load_kernel(const std::string &fn, uint8_t *dram, uint32_t &entry) {
  FILE *f = fopen(fn.c_str(), "rb");
  if(f == nullptr) {
    perror(fn.c_str());
    return false;
  }
  std::vector<uint8_t> img;
  uint8_t buf[65536];
  size_t n;
  while((n = fread(buf, 1, sizeof(buf), f)) > 0) {
    img.insert(img.end(), buf, buf + n);
  }
  fclose(f);
  const uint8_t *h = img.data();
  if((img.size() < 52) or (memcmp(h, "\177ELF", 4) != 0) or (h[4] != 1) or (h[5] != 2) or
     (be16(h + 18) != 20)) {
    fprintf(stderr, "kansas_arm: %s is not a big-endian ELF32 PowerPC file\n", fn.c_str());
    return false;
  }
  entry = be32(h + 24);
  const uint32_t phoff = be32(h + 28);
  const uint32_t phentsize = be16(h + 42), phnum = be16(h + 44);
  for(uint32_t i = 0; i < phnum; i++) {
    const uint8_t *ph = h + phoff + i * phentsize;
    if((phoff + (i + 1) * phentsize > img.size()) or (be32(ph) != 1)) {
      continue;
    }
    const uint32_t off = be32(ph + 4), paddr = be32(ph + 12);
    const uint32_t filesz = be32(ph + 16), memsz = be32(ph + 20);
    if((static_cast<uint64_t>(paddr) + memsz > RAM_SIZE) or
       (static_cast<uint64_t>(off) + filesz > img.size())) {
      fprintf(stderr, "kansas_arm: segment at 0x%08x (0x%x bytes) is outside RAM\n", paddr, memsz);
      return false;
    }
    memcpy(dram + paddr, h + off, filesz);
    memset(dram + paddr + filesz, 0, memsz - filesz);
    printf("kansas_arm: loaded 0x%08x..0x%08x\n", paddr, paddr + memsz);
  }
  return true;
}

/* --mac: the board's guest memory is the DRAM: map DDR over its sparse_mem
 * (RAM at pa 0, the ROM at ROM_PA), uncached as kansas_arm's own mapping */
static bool map_guest(sparse_mem *sm, int fd, uint64_t phys_addr) {
  const struct {
    uint32_t pa, ddr, size;
  } maps[] = {{0, 0, RAM_SIZE}, {ROM_PA, ROM_DDR, ROM_SIZE}};
  for(const auto &m : maps) {
    void *v = mmap(sm->mem + m.pa, m.size, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_FIXED, fd, phys_addr + m.ddr);
    if(v != sm->mem + m.pa) {
      perror("kansas_arm: mapping guest memory");
      return false;
    }
  }
  return true;
}

/* --mac: the board between records -- its time, its events and input, the
 * DMA, and what it tells the SoC (the interrupt, Control's VRAM BAR and mode) */
/* --snd-wav: sound out's capture ring (gc_sound.sv), drained into the .wav */
static const uint32_t SND_CAP_DDR = 0x1d000000u, SND_CAP_SIZE = 16u << 20;
static uint8_t *g_snd_cap = nullptr;
static uint32_t g_snd_rd = 0;
/* --snd-pipe: the same sound to a named pipe as f2-console records (its
 * box/audio_relay.py): "F2AU", u32 rate, u32 n, n bytes of s16le stereo, all
 * little-endian.  Each record fits PIPE_BUF, so a non-blocking write is all or
 * nothing; a full pipe (no listener keeping up) drops the record instead of
 * stalling the emulation. */
static int g_snd_pipe = -1;
static uint64_t g_snd_pipe_drops = 0;
static void snd_pipe_put(const uint8_t *be, uint32_t n, uint32_t rate) {
  static const uint32_t MAX_PCM = (4096 - 12) & ~3u;
  uint8_t rec[4096];
  for(uint32_t o = 0; o + 4 <= n; ) {
    const uint32_t k = std::min((n - o) & ~3u, MAX_PCM);
    memcpy(rec, "F2AU", 4);
    for(int i = 0; i < 4; i++) {
      rec[4 + i] = static_cast<uint8_t>(rate >> (8 * i));
      rec[8 + i] = static_cast<uint8_t>(k >> (8 * i));
    }
    for(uint32_t i = 0; i < k; i += 2) {
      rec[12 + i] = be[o + i + 1];
      rec[12 + i + 1] = be[o + i];
    }
    if(write(g_snd_pipe, rec, 12 + k) != static_cast<ssize_t>(12 + k)) {
      g_snd_pipe_drops++;
    }
    o += k;
  }
}

static void snd_drain() {
  if(g_snd_cap == nullptr) {
    return;
  }
  const uint32_t st = g_d->read32(REG_SND_STAT);
  const uint32_t wr = st & ~0xfu;
  if(wr == g_snd_rd) {
    return;
  }
  win_rmb();
  if((wr - g_snd_rd) > SND_CAP_SIZE) {
    fprintf(stderr, "kansas_arm: sound capture overran: %u bytes lost\n", wr - g_snd_rd - SND_CAP_SIZE);
    g_snd_rd = wr - SND_CAP_SIZE;
  }
  static uint8_t buf[65536];
  while(g_snd_rd != wr) {
    const uint32_t off = g_snd_rd & (SND_CAP_SIZE - 1);
    uint32_t n = std::min(wr - g_snd_rd, static_cast<uint32_t>(sizeof(buf)));
    n = std::min(n, SND_CAP_SIZE - off);
    memcpy(buf, g_snd_cap + off, n);
    if(g_snd_pipe >= 0) {
      snd_pipe_put(buf, n, mac_board_t::snd_rate((st >> 1) & 7));
    }
    g_mac->snd_wav_put(buf, n, mac_board_t::snd_rate((st >> 1) & 7));
    g_snd_rd += n;
  }
}

static void mac_tick(uint64_t t0) {
  static uint32_t irq = ~0u, vbase = ~0u, vwide = ~0u;
  static uint64_t next_mouse = 0;
  dma_rtl_drain();   /* the last record's, before any device event */
  g_s->icnt = (mono_ns() - t0) >> 4;
  g_mac->after_insn(true, false);
  if(g_s->icnt >= g_mac->input_wake) {
    g_mac->input_step();
  }
  std::deque<x_input_t> in;
  x_display_input(&in);
  for(const x_input_t &e : in) {
    if(e.kind == x_input_t::KEY) {
      g_mac->host_key(e.adb, not e.down);
    }
    else if(e.kind == x_input_t::MOVE) {
      g_mac->host_mouse(e.x, e.y);
      g_mouse_follow = true;
      g_mouse_seen = true;
      g_mouse_settled = 0;
      g_mouse_follow_end = g_s->icnt + (MOUSE_FOLLOW_NS >> 4);
    }
    else {
      g_mac->host_button(e.down);
    }
  }
  if(g_steer and (g_s->icnt >= next_mouse) and (g_mouse_seen or not g_display)) {
    snoop_line(RAW_MOUSE_LINE);
    if(g_display) {
      if(not g_mac->host_mouse_at_target()) {
	g_mouse_follow = true;
	g_mouse_settled = 0;
      }
      else if(g_mouse_follow and (++g_mouse_settled >= MOUSE_SETTLE)) {
	g_mouse_follow = false;
      }
    }
    const bool fast = (g_mouse_follow and (g_s->icnt < g_mouse_follow_end)) or not g_display;
    next_mouse = g_s->icnt + ((fast ? g_mouse_snoop_ns : MOUSE_IDLE_NS) >> 4);
  }
  dma_rtl_drain();
  dma_drain();
  if(g_dma_check) {
    dma_check(mono_ns());
  }
  if(g_mac->gc_rtl) {
    g_mac->gc_rtl->flush();
  }
  const uint32_t ni = g_s->ext_int ? 1 : 0, nb = g_mac->soc_vram_base(), nw = g_mac->soc_vram_wide() ? 1 : 0;
  if(ni != irq) {
    g_d->write32(REG_EXT_IRQ, ni);
    irq = ni;
  }
  if(nb != vbase) {
    g_d->write32(REG_VRAM_BASE, nb);
    vbase = nb;
  }
  if(nw != vwide) {
    g_d->write32(REG_VRAM_WIDE, nw);
    vwide = nw;
  }
  static uint64_t next_snd = 0;
  if(g_snd_cap and (g_s->icnt >= next_snd)) {
    snd_drain();
    next_snd = g_s->icnt + (10000000ull >> 4);   /* every 10 ms */
  }
}

/* the retire ring, oldest to newest (the Henry driver's dump_pctrace, axi.cc).
 * w0 pc, w1 resolved target, w2 data (a load's value), w3 {flags, ldst, opcode},
 * w4 {srcA_arch[1:0], srcA_ptr, pdst, exec, gap}, w5 bits [2:0] srcA_arch[4:2]. */
static void dump_rtrace() {
  const uint32_t st = g_d->read32(REG_RT_STATUS);
  const uint32_t wptr = st & 0x7fffu;
  fprintf(stderr, "### RTRACE %s wptr=%u of %u\n", ((st >> 15) & 1u) ? "FROZEN" : "RUNNING(!)", wptr, RT_SLOTS);
  fprintf(stderr, "###  idx       pc   target     data op ldst f,ds,ind,br,tk,vd,st  gap exec pdst srcA(p/a)\n");
  for(uint32_t i = 0; i < RT_SLOTS; i++) {
    const uint32_t e = (wptr + i) & (RT_SLOTS - 1u);
    const uint32_t pair = e >> 1, bank = e & 1u;
    uint32_t w[6];
    for(uint32_t k = 0; k < 6; k++) {
      g_d->write32(REG_RT_INDEX, ((k & 3u) << 15) | ((k >> 2) << 18) | (pair << 1) | bank);
      w[k] = g_d->read32(REG_RT_DATA);
    }
    if((w[0] == 0xffffffffu) and ((w[3] & 0xffu) == 0xffu)) {
      continue;   /* the odd bank's filler on a single-retire cycle */
    }
    const uint32_t fl = w[3];
    fprintf(stderr, "### RT %4u: %08x %08x %08x %02x %2u   %u%u%u%u%u%u%u  %4u %4u %4u %4u/r%u\n",
	    i, w[0], w[1], w[2], fl & 0xffu, (fl >> 8) & 0x1fu,
	    (fl >> 13) & 1u, (fl >> 14) & 1u, (fl >> 15) & 1u, (fl >> 16) & 1u,
	    (fl >> 17) & 1u, (fl >> 18) & 1u, (fl >> 19) & 1u,
	    w[4] & 0xffu, (w[4] >> 8) & 0xffu, (w[4] >> 16) & 0x7fu, (w[4] >> 23) & 0x7fu,
	    ((w[4] >> 30) & 3u) | ((w[5] & 7u) << 2));
  }
  fprintf(stderr, "### RTRACE END\n");
}

int main(int argc, char *argv[]) {
  std::string kernel, mac_rom, cdr, hd, nvram, input, fbdump, display, bp_fault, dumpram, snd_wav, snd_pipe;
  bool snd_model = false;
  uint32_t mouse_snoop_ms = MOUSE_SNOOP_NS / 1000000;
  bool mouse_rel = false, dma_model = false, gc_model = false, scsi_model = false;
  uint64_t control = 0xa0050000ULL;   /* the BD address of the axi_is_the_worst slave (Kodiak's) */
  try {
    po::options_description desc("Options");
    desc.add_options()
      ("help", "Print help messages")
      ("kernel,f", po::value<std::string>(&kernel), "Linux (simpleImage.somerset.elf, with its initramfs) on the minimal board")
      ("mac", po::value<std::string>(&mac_rom), "the Mac: boot this 4MB Old World ROM (the 8600's)")
      ("cdr", po::value<std::string>(&cdr), "--mac: a CD-ROM image (external SCSI ID 3)")
      ("hd", po::value<std::string>(&hd), "--mac: a hard disk image, written in place (external SCSI ID 0)")
      ("nvram", po::value<std::string>(&nvram), "--mac: the 8KB NVRAM image: read at start if it exists, written at exit (as ppc_iss --nvram)")
      ("input", po::value<std::string>(&input), "--mac: a script of mouse/keyboard input (as ppc_iss --input)")
      ("fbdump", po::value<std::string>(&fbdump), "--mac: at exit, write the screen as a PPM")
      ("dumpram", po::value<std::string>(&dumpram), "--mac: at exit, snoop every line out of the core's caches and write the guest RAM (RAM_SIZE bytes from pa 0) to this file")
      ("display", po::value<std::string>(&display), "--mac: the screen, keyboard and mouse on this X display (kansas_vnc.sh)")
      ("mouse-snoop-ms", po::value<uint32_t>(&mouse_snoop_ms), "--display/--input: snoop RawMouse's line every N ms (default 5); larger = fewer snoops, a laggier cursor")
      ("mouse-rel", po::bool_switch(&mouse_rel), "--display: send the pointer's motion as ADB moves, open loop (a guest without the Mac OS RawMouse global, e.g. Rhapsody)")
      ("dma-check", po::bool_switch(&g_dma_check), "--mac: snoop each inbound DMA line again 20 ms after it landed; report lines whose bytes went back to their pre-DMA values (a stale copy written back)")
      ("dma-model", po::bool_switch(&dma_model), "--mac: Curio's DBDMA channel is the board model's (mac_dbdma.cc), not the PL's engine")
      ("scsi-model", po::bool_switch(&scsi_model), "--mac: Curio's 53C94 is the board model's (mac_scsi.cc), not the PL's; implied by --dma-model and --gc-model")
      ("snd-model", po::bool_switch(&snd_model), "--mac: sound out (AWACS, channel 8) is the board model's, not the PL's (gc_sound.sv); implied by --scsi-model")
      ("snd-wav", po::value<std::string>(&snd_wav), "--mac: write the sound output as a .wav (the PL's capture ring, or the model's)")
      ("snd-pipe", po::value<std::string>(&snd_pipe), "--mac: also stream the PL's sound capture to this named pipe as f2-console audio records (dropped when the pipe is full)")
      ("gc-model", po::bool_switch(&gc_model), "--mac: Grand Central's interrupt controller is the board model's, not the PL's")
      ("bp-fault", po::value<std::string>(&bp_fault), "freeze on a fault at this pc (hex) and dump the retire ring at exit (trace bits only)")
      ("control", po::value<uint64_t>(&control), "physical address of the S00_AXI registers")
      ;
    po::variables_map vm;
    po::store(po::parse_command_line(argc, argv, desc), vm);
    if(vm.count("help") or ((vm.count("kernel") != 0) == (vm.count("mac") != 0))) {
      std::cout << desc << "\n";
      return vm.count("help") ? 0 : -1;
    }
    po::notify(vm);
  }
  catch(po::error &e) {
    std::cerr << "command-line error : " << e.what() << "\n";
    return -1;
  }

#ifdef KANSAS_F2
  /* AWS F2 (f2_pci.hh): the registers are the OCL BAR, the DRAM the card DDR
   * behind PCIS from offset 0; --display reads the VRAM through that BAR too */
  (void)control;
  uint64_t phys_addr = 0;
  const std::string bdf = f2_find_bdf();
  if(bdf.empty()) {
    fprintf(stderr, "kansas_arm: no F2 CL (PCI %04x:%04x) found; set F2_BDF\n", F2_VENDOR, F2_DEVICE);
    return 1;
  }
  int fd = f2_open(bdf, "resource0");
  void *ocl = (fd < 0) ? MAP_FAILED : mmap(nullptr, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  if(ocl == MAP_FAILED) {
    perror("kansas_arm: mapping the OCL BAR");
    return 1;
  }
  close(fd);
  g_d = new Driver(static_cast<volatile uint32_t*>(ocl));
  if(g_d->read32(REG_MAGIC) != MAGIC) {
    fprintf(stderr, "kansas_arm: no core behind %s\n", bdf.c_str());
    return 1;
  }
  fd = f2_open(bdf, "resource4_wc");
  if(fd < 0) {
    return 1;
  }
#else
  /* the reserved DRAM and the PL's registers */
  uint64_t phys_addr = 0;
  int fd = open("/dev/rv64core_fpga", O_RDWR | O_SYNC);
  if(fd < 0 or ioctl(fd, 0, &phys_addr) < 0) {
    fprintf(stderr, "kansas_arm: cannot get the FPGA memory region\n");
    return 1;
  }
  close(fd);
  g_d = new Driver(control);
  if(g_d->read32(REG_MAGIC) != MAGIC) {
    fprintf(stderr, "kansas_arm: no core at 0x%llx\n", static_cast<unsigned long long>(control));
    return 1;
  }
  fd = open("/dev/mem", O_RDWR | O_SYNC);
  if(fd < 0) {
    perror("/dev/mem");
    return 1;
  }
#endif
  void *v = mmap(nullptr, DRAM_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, phys_addr);
  if(v == MAP_FAILED) {
    perror("mmap");
    return 1;
  }
  uint8_t *dram = static_cast<uint8_t*>(v);
  memset(dram, 0, DRAM_SIZE);

  if(not mac_rom.empty()) {
    /* the Mac: its board, its memory the DRAM's */
    sparse_mem *sm = new sparse_mem();
    if(not map_guest(sm, fd, phys_addr)) {
      return 1;
    }
    g_s = new state_t(*sm);
    g_mac = new mac_board_t(g_s);
    g_mac->ram_size = RAM_SIZE;   /* the SoC's (machine.vh PPC_RAM_TOP), as kansas_core --mac */
    /* both ESCC ports to stdout (as ppc_iss): A is Open Firmware's ttya, B
     * AIX's console */
    g_mac->serial_out = [](int ch, uint8_t v) {
      (void)ch;
      fputc(v, stdout);
    };
    if(not g_mac->load_rom(mac_rom)) {
      fprintf(stderr, "kansas_arm: %s is not a 4MB ROM image\n", mac_rom.c_str());
      return 1;
    }
    if(not g_mac->attach_cdrom(cdr)) {
      fprintf(stderr, "kansas_arm: cannot open CD-ROM image %s\n", cdr.c_str());
      return 1;
    }
    if(not hd.empty() and not g_mac->attach_hd(hd)) {
      fprintf(stderr, "kansas_arm: cannot open hard disk image %s\n", hd.c_str());
      return 1;
    }
    if(not nvram.empty() and not g_mac->nvram_open(nvram)) {
      fprintf(stderr, "kansas_arm: %s is not an 8KB NVRAM image\n", nvram.c_str());
      return 1;
    }
    if(not snd_wav.empty() and not g_mac->snd_wav_open(snd_wav)) {
      fprintf(stderr, "kansas_arm: cannot write %s\n", snd_wav.c_str());
      return 1;
    }
    if(not input.empty() and not g_mac->input_open(input)) {
      fprintf(stderr, "kansas_arm: cannot open input script %s\n", input.c_str());
      return 1;
    }
    g_mac->use_vram(dram + VRAM_DDR);
    g_steer = (not display.empty() or not input.empty()) and not mouse_rel;
    g_display = not display.empty();
    g_mac->host_mouse_rel(mouse_rel);
    /* wall-clock time: a timer callback re-arms from its own due time */
    g_mac->sched_from_due = true;
    g_mouse_snoop_ns = static_cast<uint64_t>(mouse_snoop_ms) * 1000000;
    g_mac->dma_wr_hook = dma_wr;
    g_mac->dma_rd_ready_hook = dma_rd_ready;
#ifdef KANSAS_F2
    const uint8_t *vram_bar = dram + VRAM_DDR;
#else
    const uint8_t *vram_bar = nullptr;
#endif
    if(not display.empty() and not x_display_start(display, g_mac, phys_addr + VRAM_DDR, vram_bar)) {
      return 1;
    }
    printf("kansas_arm: DRAM at 0x%llx, the Mac ROM %s\n", static_cast<unsigned long long>(phys_addr),
	   mac_rom.c_str());
  }
  else {
    /* the kernel, and the stub at the reset vector */
    uint32_t entry = 0;
    if(not load_kernel(kernel, dram, entry)) {
      return 1;
    }
    uint32_t stub[8];
    sysboard_reset_stub(entry, stub);
    uint8_t *sp = dram + ROM_DDR + (RESET_PC & 0x3fffffu);
    for(int i = 0; i < 8; i++) {
      for(int b = 0; b < 4; b++) {
	sp[4 * i + b] = static_cast<uint8_t>(stub[i] >> (24 - 8 * b));
      }
    }
    printf("kansas_arm: DRAM at 0x%llx, kernel entry 0x%08x, stub at 0x%08x\n",
	   static_cast<unsigned long long>(phys_addr), entry, RESET_PC);
  }
  close(fd);

  win_svc_t &win = g_win;
  win_dev_t dev;
  dev.ctx = nullptr;
  dev.read = win_read;
  dev.write = win_write;
  win_init(&win, dram + WIN_STG_PA, doorbell, nullptr, dev);
  win_marker_init(dram + WIN_STG_PA);   /* win_flush(): before staging doorbells */

  /* reset the PL (core, window), then resume at the reset vector */
  g_d->write32(REG_BASE, static_cast<uint32_t>(phys_addr));
  g_d->write32(REG_MASK, static_cast<uint32_t>(DRAM_SIZE - 1));
  g_d->write32(REG_CONTROL0, 0);
  for(uint32_t r : {(uint32_t)WIN_DB_ANS_LO, (uint32_t)WIN_DB_ANS_HI, (uint32_t)WIN_DB_ANS_SEQ,
		    (uint32_t)WIN_DB_CONS, (uint32_t)REG_EXT_IRQ, (uint32_t)REG_VRAM_WIDE,
		    (uint32_t)REG_VRAM_BASE, (uint32_t)REG_SNOOP_SEQ, (uint32_t)REG_DMA_CMD,
		    (uint32_t)REG_SCSI_CTL, (uint32_t)REG_SCSI_ANS,
		    (uint32_t)REG_GC_BASE, (uint32_t)REG_GC_CMD}) {
    g_d->write32(r, 0);
  }
  g_d->write32(REG_RESUME_PC, RESET_PC);
  g_d->write32(REG_CONTROL, CTRL_RESET);
  usleep(10000);
  g_d->write32(REG_CONTROL, 0);
  for(int i = 0; (i < 1000) and not (g_d->read32(REG_STATUS) & STATUS_READY); i++) {
    usleep(1000);
  }
  if(not (g_d->read32(REG_STATUS) & STATUS_READY)) {
    fprintf(stderr, "kansas_arm: the core is not ready after reset (status 0x%08x)\n", g_d->read32(REG_STATUS));
    return 1;
  }
  if(g_mac and not dma_model) {
    dbdma_hw_t hw;
    hw.cmd = [](uint32_t data, uint32_t cmd) {
      g_d->write32(REG_DMA_DATA, data);
      g_d->write32(REG_DMA_CMD, cmd);
    };
    hw.stat = [](int i) {
      return g_d->read32(REG_DMA_STAT[i]);
    };
    hw.in = dram + WIN_STG_PA + DMA_STG_IN;
    hw.out = dram + WIN_STG_PA + DMA_STG_OUT;
    g_mac->curio_dma_rtl(hw);
    /* a bitstream without the engine never answers */
    const uint64_t t = mono_ns();
    while(g_mac->curio_rtl->busy()) {
      g_mac->curio_rtl->step();
      if(mono_ns() - t > 100000000ULL) {
	fprintf(stderr, "kansas_arm: no DBDMA engine in this bitstream (--dma-model runs without it)\n");
	return 1;
      }
    }
  }
  if(g_mac and not gc_model) {
    gc_hw_t hw;
    hw.cmd = [](uint32_t data, uint32_t cmd) {
      g_d->write32(REG_GC_DATA, data);
      g_d->write32(REG_GC_CMD, cmd);
    };
    hw.stat = [](int i) {
      return g_d->read32(REG_GC_STAT + i);
    };
    hw.base = [](uint32_t base) {
      g_d->write32(REG_GC_BASE, base);
    };
    hw.dma_pending = []() {
      return not g_dma_lines.empty() or (g_mac->curio_rtl and g_mac->curio_rtl->busy());
    };
    g_mac->gc_intc_rtl(hw);
    /* a bitstream without the controller reads 0 (nothing is raised yet) */
    g_mac->gc_rtl->op(gc_rtl_t::OP_MASK, 0x5aa5c33cu);
    if(g_mac->gc_rtl->stat(1) != 0x5aa5c33cu) {
      fprintf(stderr, "kansas_arm: no interrupt controller in this bitstream (--gc-model runs without it)\n");
      return 1;
    }
    g_mac->gc_rtl->op(gc_rtl_t::OP_MASK, 0);
  }
  if(g_mac and not (dma_model or gc_model or scsi_model)) {
    scsi_hw_t hw;
    hw.cmd = [](uint32_t data, uint32_t cmd) {
      g_d->write32(REG_DMA_DATA, data);
      g_d->write32(REG_DMA_CMD, cmd);
    };
    hw.ack = []() {
      return g_d->read32(REG_SCSI_ACK) >> 1;
    };
    hw.ack_data = []() {
      return g_d->read32(REG_SCSI_ACK_DATA);
    };
    hw.req = []() {
      return g_d->read32(REG_SCSI_REQ);
    };
    hw.ans = [](uint32_t v) {
      g_d->write32(REG_SCSI_ANS, v);
    };
    hw.ctl = [](uint32_t v) {
      g_d->write32(REG_SCSI_CTL, v);
    };
    hw.stat = [](int i) {
      return g_d->read32(REG_DMA_STAT[i]);
    };
    hw.in = dram + WIN_STG_PA + DMA_STG_IN;
    hw.out = dram + WIN_STG_PA + DMA_STG_OUT;
    hw.snd = not snd_model;
    g_mac->curio_scsi_rtl(hw);
    if(g_mac->snd_rtl and not snd_pipe.empty()) {
      g_snd_pipe = open(snd_pipe.c_str(), O_WRONLY | O_NONBLOCK);
      if(g_snd_pipe < 0) {
	perror("kansas_arm: --snd-pipe (needs a reader, e.g. f2-console's audio_relay.py)");
	return 1;
      }
    }
    if(g_mac->snd_rtl and (not snd_wav.empty() or g_snd_pipe >= 0)) {
      g_snd_cap = dram + SND_CAP_DDR;
      g_snd_rd = g_d->read32(REG_SND_STAT) & ~0xfu;
    }
    const uint64_t t = mono_ns();
    while(g_mac->curio_scsi->busy()) {
      g_mac->curio_scsi->step();
      if(mono_ns() - t > 100000000ULL) {
	fprintf(stderr, "kansas_arm: no 53C94 in this bitstream (--scsi-model runs without it)\n");
	return 1;
      }
    }
  }
  uint32_t bp_ctl = 0;
  if(not bp_fault.empty()) {
    g_d->write32(REG_BP_PC, static_cast<uint32_t>(std::stoul(bp_fault, nullptr, 16)));
    bp_ctl = CTRL_BP_ENABLE | CTRL_BP_FAULT_ONLY;
  }
  g_d->write32(REG_CONTROL, CTRL_RESUME | bp_ctl);
  usleep(1000);
  g_d->write32(REG_CONTROL, bp_ctl);
  printf("kansas_arm: running: status 0x%08x, %u insns, last pc 0x%08x\n",
	 g_d->read32(REG_STATUS), g_d->read32(REG_INSNS), g_d->read32(REG_LAST_PC));
  fflush(stdout);

  /* the console: stdin raw (the 16550 polls it); ^C stops */
  struct termios old_tio, tio;
  const bool tty = (tcgetattr(0, &old_tio) == 0);
  if(tty) {
    tio = old_tio;
    tio.c_lflag &= ~(ICANON | ECHO);
    tcsetattr(0, TCSANOW, &tio);
  }
  signal(SIGINT, on_int);
  setvbuf(stdout, nullptr, _IONBF, 0);
  const uint64_t t0 = mono_ns();
  /* --dumpram: on ^C keep serving records (a snoop waits on the core's held
   * load, which only the live loop retires) and snoop guest RAM a chunk at a
   * time; exit once every line has been snooped */
  uint32_t dump_line = 0;
  while(not g_sysb.halted and not (g_mac and g_mac->power_request)) {
    if(g_stop) {
      if(dumpram.empty() or (dump_line >= RAM_SIZE)) {
	break;
      }
      for(uint32_t k = 0; (k < 1024) and (dump_line < RAM_SIZE); k++, dump_line += 16) {
	dump_snoop_line(dump_line);
      }
      if((dump_line & 0xffffffu) == 0) {
	fprintf(stderr, "kansas_arm: dumpram snooped 0x%08x\n", dump_line);
      }
    }
    if(g_mac) {
      mac_tick(t0);
    }
    if(g_mac and g_mac->curio_scsi) {
      scsi_rtl_t *c = g_mac->curio_scsi;
      (void)c->target();
      c->step();
      scsi_rtl_t::next_t n = c->next(&win);
      while(n == scsi_rtl_t::WAIT) {   /* (a few reads: it waits for nothing) */
	n = c->next(&win);
      }
      if(n == scsi_rtl_t::NACK) {
	win_nack_held(&win, g_d->read32(REG_WIN_HELD));
	continue;
      }
    }
    if(not win_service_one(&win)) {
      continue;
    }
    if(win.bad_records != 0) {
      fprintf(stderr, "kansas_arm: a bad window record, stopping\n");
      break;
    }
  }
  if(tty) {
    tcsetattr(0, TCSANOW, &old_tio);
  }
  x_display_stop();
  const uint64_t insns = read64(REG_INSNS), cycles = read64(REG_CYCLE_LO);
  printf("\nkansas_arm: %s, %llu insns, %llu cycles, ipc %.3f, last pc 0x%08x\n",
	 g_sysb.halted ? "sim-control exit" : "stopped",
	 static_cast<unsigned long long>(insns), static_cast<unsigned long long>(cycles),
	 cycles ? static_cast<double>(insns) / cycles : 0.0, g_d->read32(REG_LAST_PC));
  if(g_sysb.halted) {
    printf("kansas_arm: exit(%d)\n", g_sysb.exit_code);
  }
  if(bp_ctl != 0) {
    printf("kansas_arm: debug status 0x%08x (dbg_frozen = bits [10:8])\n", g_d->read32(0x26));
    dump_rtrace();
  }
  printf("kansas_arm: %llu records (%llu stores, %llu reads, %llu bad), %llu loads NACKed\n",
	 static_cast<unsigned long long>(win.cons), static_cast<unsigned long long>(win.stores),
	 static_cast<unsigned long long>(win.reads), static_cast<unsigned long long>(win.bad_records),
	 static_cast<unsigned long long>(win.nacks));
  if(g_snd_pipe >= 0) {
    printf("kansas_arm: --snd-pipe: %llu audio records dropped (pipe full)\n",
	   static_cast<unsigned long long>(g_snd_pipe_drops));
  }
  if(g_mac) {
    if(g_mac->curio_scsi) {
      const scsi_rtl_t *c = g_mac->curio_scsi;
      printf("kansas_arm: 53C94: %llu register accesses from the window, %llu requests to the targets, %llu bytes in, %llu out, %llu register quads\n",
	     static_cast<unsigned long long>(c->n_accs), static_cast<unsigned long long>(c->n_reqs),
	     static_cast<unsigned long long>(c->n_in), static_cast<unsigned long long>(c->n_out),
	     static_cast<unsigned long long>(c->n_quads));
    }
    if(g_mac->curio_rtl) {
      const dbdma_rtl_t *r = g_mac->curio_rtl;
      printf("kansas_arm: DBDMA engine: %llu commands, %llu bytes in, %llu out, %llu register quads\n",
	     static_cast<unsigned long long>(r->n_cmds), static_cast<unsigned long long>(r->n_in),
	     static_cast<unsigned long long>(r->n_out), static_cast<unsigned long long>(r->n_quads));
    }
    printf("kansas_arm: %llu line snoops (%llu for outbound DMA)\n", static_cast<unsigned long long>(g_snoops),
	   static_cast<unsigned long long>(g_out_snoops));
    if(g_dma_check) {
      printf("kansas_arm: dma-check: %llu lines checked, %llu reverted to pre-DMA data, %llu changed by the guest\n",
	     static_cast<unsigned long long>(g_dma_chk_n), static_cast<unsigned long long>(g_dma_chk_stale),
	     static_cast<unsigned long long>(g_dma_chk_changed));
    }
    g_mac->report();
    snd_drain();
    g_mac->snd_wav_close();
    if(not fbdump.empty()) {
      g_mac->fb_dump(fbdump.c_str());
    }
    if(not dumpram.empty()) {
      /* every line was snooped (WBINV) out of the core's caches in the loop
       * above, so DRAM is current */
      FILE *fp = fopen(dumpram.c_str(), "wb");
      if(fp == nullptr) {
	perror(dumpram.c_str());
      }
      else {
	fwrite(g_s->mem.mem, 1, RAM_SIZE, fp);
	fclose(fp);
	printf("kansas_arm: wrote %s (0x%x bytes of guest RAM)\n", dumpram.c_str(), RAM_SIZE);
      }
    }
    g_mac->nvram_save();
  }
  return g_sysb.halted ? g_sysb.exit_code : 0;
}

/* kansas_arm.cc -- the ARM side of Kansas (the somerset Power Mac 8600 SoC) on
 * the Ultra96-v2, for now its Linux bring-up (plan A): the minimal board.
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
 * polls stdin (raw).  A store to sim-control (poweroff) ends the run. */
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
#include <boost/program_options.hpp>
#include "driver.hh"
#include "sysboard.hh"
#include "win_service.h"

namespace po = boost::program_options;

/* S00_AXI registers (Kodiak's map; the Kansas meanings in ip_hdl/axi_is_the_worst_v1_0.v) */
enum {
  REG_CONTROL0 = 0x00, REG_STATUS = 0x03, REG_CONTROL = 0x04, REG_RESUME_PC = 0x05,
  REG_BASE = 0x06, REG_LAST_PC = 0x07, REG_MAGIC = 0x08, REG_MASK = 0x08,
  REG_INSNS = 0x28, REG_CYCLE_LO = 0x2a, REG_CYCLE_HI = 0x2b,
  REG_EXT_IRQ = 0x2a,      /* write : [0] the board's interrupt output */
  REG_VRAM_WIDE = 0x35,    /* write : [0] Control's wide mode */
  REG_VRAM_BASE = 0x36,    /* write : Control's BAR 2 (0 = unset) */
};
static const uint32_t CTRL_RESET = 1u << 0, CTRL_RESUME = 1u << 1;
static const uint32_t STATUS_READY = 1u << 0;   /* ready_for_resume */
static const uint32_t MAGIC = 0x7370696d;
static const uint64_t DRAM_SIZE = 496ULL << 20;   /* reserved by the kernel: never past it */
static const uint32_t RAM_SIZE = 0x10000000u;     /* machine.vh PPC_RAM_TOP */
static const uint32_t ROM_DDR = 0x10000000u;      /* kansas_soc ROM_DDR */
static const uint32_t RESET_PC = 0xfff00100u;

static Driver *g_d = nullptr;
static sysboard_t g_sysb;
static volatile sig_atomic_t g_stop = 0;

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

/* a record's lanes are in address order; the board's values are big-endian
 * (top.cc's win_dev_read / win_dev_write) */
static uint64_t win_read(void *, uint64_t pa, uint32_t bytes) {
  const uint64_t v = g_sysb.ld(static_cast<uint32_t>(pa), bytes);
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
  g_sysb.st(static_cast<uint32_t>(pa), bytes, be);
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

int main(int argc, char *argv[]) {
  std::string kernel;
  uint64_t control = 0xa0050000ULL;   /* the BD address of the axi_is_the_worst slave (Kodiak's) */
  try {
    po::options_description desc("Options");
    desc.add_options()
      ("help", "Print help messages")
      ("kernel,f", po::value<std::string>(&kernel)->required(), "Linux (simpleImage.somerset.elf, with its initramfs)")
      ("control", po::value<uint64_t>(&control), "physical address of the S00_AXI registers")
      ;
    po::variables_map vm;
    po::store(po::parse_command_line(argc, argv, desc), vm);
    if(vm.count("help")) {
      std::cout << desc << "\n";
      return 0;
    }
    po::notify(vm);
  }
  catch(po::error &e) {
    std::cerr << "command-line error : " << e.what() << "\n";
    return -1;
  }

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
  void *v = mmap(nullptr, DRAM_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, phys_addr);
  if(v == MAP_FAILED) {
    perror("mmap");
    return 1;
  }
  uint8_t *dram = static_cast<uint8_t*>(v);
  memset(dram, 0, DRAM_SIZE);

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

  win_svc_t win;
  win_dev_t dev;
  dev.ctx = nullptr;
  dev.read = win_read;
  dev.write = win_write;
  win_init(&win, dram + WIN_STG_PA, doorbell, nullptr, dev);

  /* reset the PL (core, window), then resume at the reset vector */
  g_d->write32(REG_BASE, static_cast<uint32_t>(phys_addr));
  g_d->write32(REG_MASK, static_cast<uint32_t>(DRAM_SIZE - 1));
  g_d->write32(REG_CONTROL0, 0);
  for(uint32_t r : {(uint32_t)WIN_DB_ANS_LO, (uint32_t)WIN_DB_ANS_HI, (uint32_t)WIN_DB_ANS_SEQ,
		    (uint32_t)WIN_DB_CONS, (uint32_t)REG_EXT_IRQ, (uint32_t)REG_VRAM_WIDE,
		    (uint32_t)REG_VRAM_BASE}) {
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
  g_d->write32(REG_CONTROL, CTRL_RESUME);
  usleep(1000);
  g_d->write32(REG_CONTROL, 0);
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
  while(not g_stop and not g_sysb.halted) {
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
  const uint64_t insns = read64(REG_INSNS), cycles = read64(REG_CYCLE_LO);
  printf("\nkansas_arm: %s, %llu insns, %llu cycles, ipc %.3f, last pc 0x%08x\n",
	 g_sysb.halted ? "sim-control exit" : "stopped",
	 static_cast<unsigned long long>(insns), static_cast<unsigned long long>(cycles),
	 cycles ? static_cast<double>(insns) / cycles : 0.0, g_d->read32(REG_LAST_PC));
  if(g_sysb.halted) {
    printf("kansas_arm: exit(%d)\n", g_sysb.exit_code);
  }
  printf("kansas_arm: %llu records (%llu stores, %llu reads, %llu bad)\n",
	 static_cast<unsigned long long>(win.cons), static_cast<unsigned long long>(win.stores),
	 static_cast<unsigned long long>(win.reads), static_cast<unsigned long long>(win.bad_records));
  return g_sysb.halted ? g_sysb.exit_code : 0;
}

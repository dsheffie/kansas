#ifndef __F2_PCI_HH__
#define __F2_PCI_HH__
/* AWS F2 host side (make F2=1 -> kansas_f2): the CL's control registers are its
 * OCL window (app PF BAR0) and Kansas's DRAM is the card DDR behind PCIS (app PF
 * BAR4) at offset 0 -- kansas_arm writes DDR base 0 into register 6, so a DDR
 * offset is the same one the Zynq build uses from its reserved-memory base.
 * Both are mapped through sysfs (no AWS SDK, no kernel module); BAR4 is mapped
 * write-combining (resource4_wc), so a store barrier (win_wmb, a full fence on
 * x86) must precede every doorbell, as win_service.h already does.
 * From the mips host driver's f2_pci.hh (driver-ip28, same author), plus the
 * Driver stand-in below. */
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <dirent.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>

/* the CL's PCIe ids (cl_id_defines.vh CL_SH_ID0) */
static const uint32_t F2_VENDOR = 0x1d0f;
static const uint32_t F2_DEVICE = 0xf010;

static inline uint32_t f2_read_hex(const std::string &path) {
  FILE *f = fopen(path.c_str(), "r");
  if(f == nullptr) {
    return 0;
  }
  unsigned v = 0;
  if(fscanf(f, "%x", &v) != 1) {
    v = 0;
  }
  fclose(f);
  return v;
}

/* the app PF of the first loaded CL, or $F2_BDF (e.g. 0000:34:00.0) */
static inline std::string f2_find_bdf() {
  static const char *env = getenv("F2_BDF");
  if(env != nullptr) {
    return env;
  }
  std::string found;
  DIR *d = opendir("/sys/bus/pci/devices");
  if(d == nullptr) {
    return found;
  }
  struct dirent *e;
  while((e = readdir(d)) != nullptr) {
    if(e->d_name[0] == '.') {
      continue;
    }
    std::string dev = std::string("/sys/bus/pci/devices/") + e->d_name;
    if((f2_read_hex(dev + "/vendor") == F2_VENDOR) and (f2_read_hex(dev + "/device") == F2_DEVICE)) {
      if(found.empty() or (std::string(e->d_name) < found)) {
        found = e->d_name;
      }
    }
  }
  closedir(d);
  return found;
}

/* a BAR's sysfs resource file (resource0, resource4_wc, ...), opened for mmap */
static inline int f2_open(const std::string &bdf, const char *res) {
  std::string path = "/sys/bus/pci/devices/" + bdf + "/" + res;
  int fd = open(path.c_str(), O_RDWR | O_SYNC);
  if(fd < 0) {
    perror(path.c_str());
  }
  return fd;
}

/* the control registers, with the Ultra96 Driver's interface (read32/write32 of
 * a word index), over the OCL BAR */
class Driver {
  volatile uint32_t *ptr32;
public:
  explicit Driver(volatile uint32_t *p) : ptr32(p) {}
  uint32_t read32(int port) {
    return ptr32[port];
  }
  void write32(int port, uint32_t value) {
    ptr32[port] = value;
  }
};

#endif

#ifndef __X_DISPLAY_HH__
#define __X_DISPLAY_HH__
/* --display: Control's screen in an X11 window (on the board, the Xtightvnc
 * display kansas_vnc.sh starts, viewed over VNC), and the window's keyboard
 * and mouse as the Mac's ADB keyboard and mouse.  A thread of its own redraws.
 * After Kodiak's arm/x_display.{hh,cc}. */

#include <cstdint>
#include <deque>
#include <string>

class mac_board_t;

/* one input event from the window */
struct x_input_t {
  enum kind_t { KEY, MOVE, BUTTON } kind;
  uint8_t adb;         /* KEY: an ADB key code */
  bool down;           /* KEY, BUTTON */
  int32_t x, y;        /* MOVE: the pointer's position in the window = the screen */
};

/* vram_pa: Control's VRAM in the FPGA's DRAM (kansas_soc VRAM_DDR; the core's
 * stores go there, never to the model), 4 MB, read through a cacheable
 * mapping of its own.  vram_bar (F2): the VRAM already mapped through the
 * card's PCIe BAR instead; each frame copies it to a local buffer first (one
 * 64 B streaming read per line, not a PCIe round trip per pixel byte), and
 * vram_pa is unused.  false: the display or the VRAM cannot be opened, or the
 * display is not 24-bit RGB888. */
bool x_display_start(const std::string &disp, const mac_board_t *mac, uint64_t vram_pa,
		     const uint8_t *vram_bar);
void x_display_stop();
/* append the input events since the last call */
void x_display_input(std::deque<x_input_t> *out);

#endif

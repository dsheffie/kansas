/* x_display.cc -- kansas_arm --display (x_display.hh), after Kodiak's: one
 * thread owns the X connection, redraws the rows that changed at FRAME_NS,
 * and queues key and pointer events for the main loop, which hands them to
 * the board's Cuda (mac_board_t::host_key etc).
 *
 * Threads: render() only reads the board (its mode, its CLUT), so it runs
 * here, racing the main loop's register writes (a frame can tear; the next one
 * is right).
 *
 * The VRAM is read through a mapping of its own, cacheable and read-only:
 * kansas_arm's O_SYNC (device) mapping is ~10x slower to read (Kodiak: 4 MB in
 * ~80 ms against ~7 ms).  The ARM's caches are not coherent with the PL's
 * writes, so the VRAM is cleaned+invalidated (dc civac, allowed at EL0 on
 * arm64 Linux) before each frame; this mapping is never written, so the clean
 * is a no-op.
 *
 * The mouse: the window's pointer is absolute, the ADB mouse relative (and the
 * Mac accelerates it), so the board steers the Mac's cursor to the pointer,
 * closed loop on the Mac's RawMouse (mac_cuda_t::mouse_target). */
#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <mutex>
#include <thread>
#include <vector>
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/keysym.h>
#ifdef __x86_64__
#include <immintrin.h>
#endif
#include "mac_board.hh"
#include "x_display.hh"

static const long FRAME_NS = 40000000L;              /* 25 Hz */
static const uint32_t MAX_W = 1280, MAX_H = 1024;     /* Control's largest mode */
static const uint32_t VRAM_SIZE = 4u << 20;

static std::thread g_thr;
static std::atomic<bool> g_stop{false};
static std::mutex g_lock;
static std::deque<x_input_t> g_in;

/* drop [p, p+n) from the ARM's caches so the next read comes from DRAM */
static void cache_inval(const uint8_t *p, uint32_t n) {
#ifdef __aarch64__
  for(uint32_t i = 0; i < n; i += 64) {
    asm volatile("dc civac, %0" :: "r"(p + i) : "memory");
  }
  asm volatile("dsb sy" ::: "memory");
#else
  (void)p;
  (void)n;
#endif
}

/* F2: the VRAM through the card's write-combining BAR.  A plain load there is
 * an uncached PCIe read; MOVNTDQA reads a whole 64 B line into a streaming
 * buffer, so the four 16 B loads of a line cost one round trip. */
#ifdef __x86_64__
__attribute__((target("sse4.1")))
static void bar_copy(uint8_t *dst, const uint8_t *src, uint32_t n) {
  for(uint32_t i = 0; i < n; i += 16) {
    const __m128i v = _mm_stream_load_si128(reinterpret_cast<__m128i *>(const_cast<uint8_t *>(src + i)));
    _mm_storeu_si128(reinterpret_cast<__m128i *>(dst + i), v);
  }
}
#else
static void bar_copy(uint8_t *dst, const uint8_t *src, uint32_t n) {
  memcpy(dst, src, n);
}
#endif

static void push_input(const x_input_t &e) {
  std::lock_guard<std::mutex> lk(g_lock);
  g_in.push_back(e);
}

void x_display_input(std::deque<x_input_t> *out) {
  std::lock_guard<std::mutex> lk(g_lock);
  while(not g_in.empty()) {
    out->push_back(g_in.front());
    g_in.pop_front();
  }
}

/* an unshifted X keysym -> ADB key code (the Apple Extended Keyboard's);
 * 0xff = no such key.  The Command key: a VNC viewer rarely sends Super/Meta,
 * so left Alt is Command as well; right Alt is Option. */
static uint8_t keysym_to_adb(KeySym k) {
  static const uint8_t letters[26] = {
    0x00, 0x0b, 0x08, 0x02, 0x0e, 0x03, 0x05, 0x04, 0x22, 0x26, 0x28, 0x25, 0x2e,   /* a-m */
    0x2d, 0x1f, 0x23, 0x0c, 0x0f, 0x01, 0x11, 0x20, 0x09, 0x0d, 0x07, 0x10, 0x06,   /* n-z */
  };
  static const uint8_t digits[10] = {0x1d, 0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1a, 0x1c, 0x19};
  static const uint8_t fkeys[12] = {0x7a, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6d, 0x67, 0x6f};
  if(k >= XK_a and k <= XK_z) {
    return letters[k - XK_a];
  }
  if(k >= XK_0 and k <= XK_9) {
    return digits[k - XK_0];
  }
  if(k >= XK_F1 and k <= XK_F12) {
    return fkeys[k - XK_F1];
  }
  switch(k)
    {
    case XK_Return:       return 0x24;
    case XK_KP_Enter:     return 0x4c;
    case XK_Escape:       return 0x35;
    case XK_BackSpace:    return 0x33;
    case XK_Tab:          return 0x30;
    case XK_space:        return 0x31;
    case XK_minus:        return 0x1b;
    case XK_equal:        return 0x18;
    case XK_bracketleft:  return 0x21;
    case XK_bracketright: return 0x1e;
    case XK_backslash:    return 0x2a;
    case XK_semicolon:    return 0x29;
    case XK_apostrophe:   return 0x27;
    case XK_grave:        return 0x32;
    case XK_comma:        return 0x2b;
    case XK_period:       return 0x2f;
    case XK_slash:        return 0x2c;
    case XK_Caps_Lock:    return 0x39;
    case XK_Insert:       return 0x72;   /* Help */
    case XK_Home:         return 0x73;
    case XK_Prior:        return 0x74;
    case XK_Delete:       return 0x75;   /* forward delete */
    case XK_End:          return 0x77;
    case XK_Next:         return 0x79;
    case XK_Left:         return 0x3b;
    case XK_Right:        return 0x3c;
    case XK_Down:         return 0x3d;
    case XK_Up:           return 0x3e;
    case XK_Control_L:    return 0x36;
    case XK_Control_R:    return 0x36;
    case XK_Shift_L:      return 0x38;
    case XK_Shift_R:      return 0x38;
    case XK_Alt_L:        return 0x37;   /* Command, see above */
    case XK_Super_L:      return 0x37;
    case XK_Super_R:      return 0x37;
    case XK_Meta_L:       return 0x37;
    case XK_Meta_R:       return 0x37;
    case XK_Alt_R:        return 0x3a;   /* Option */
    default:              return 0xff;
    }
}

struct x_win_t {
  Display *dpy = nullptr;
  Visual *vis = nullptr;
  Window win = 0;
  GC gc = nullptr;
  XImage *img = nullptr;
  uint32_t w = 0, h = 0;
};

/* (re)size the window and the XImage over cur to w x h */
static void x_resize(x_win_t *x, std::vector<uint32_t> *cur, uint32_t w, uint32_t h) {
  if(x->img != nullptr) {
    x->img->data = nullptr;   /* the vector owns the pixels */
    XDestroyImage(x->img);
  }
  x->w = w;
  x->h = h;
  XResizeWindow(x->dpy, x->win, w, h);
  x->img = XCreateImage(x->dpy, x->vis, 24, ZPixmap, 0, reinterpret_cast<char *>(cur->data()),
			w, h, 32, w * 4);
}

static void x_main(x_win_t x, const mac_board_t *mac, const uint8_t *vram, const uint8_t *bar) {
  std::vector<uint32_t> cur(MAX_W * MAX_H), prev(MAX_W * MAX_H, 0);
  std::vector<uint8_t> shadow(bar ? VRAM_SIZE : 0);
  if(bar) {
    vram = shadow.data();
  }
  bool full = true;
  struct timespec next;
  clock_gettime(CLOCK_MONOTONIC, &next);
  while(not g_stop.load(std::memory_order_relaxed)) {
    while(XPending(x.dpy)) {
      XEvent e;
      XNextEvent(x.dpy, &e);
      if(e.type == Expose) {
	full = true;
      }
      else if(e.type == KeyPress or e.type == KeyRelease) {
	/* X autorepeat is a Release+Press pair with one timestamp; the Mac
	 * repeats keys itself */
	if(e.type == KeyRelease and XPending(x.dpy)) {
	  XEvent nx;
	  XPeekEvent(x.dpy, &nx);
	  if(nx.type == KeyPress and nx.xkey.time == e.xkey.time and nx.xkey.keycode == e.xkey.keycode) {
	    XNextEvent(x.dpy, &nx);
	    continue;
	  }
	}
	const uint8_t adb = keysym_to_adb(XLookupKeysym(&e.xkey, 0));
	if(adb != 0xff) {
	  push_input({x_input_t::KEY, adb, e.type == KeyPress, 0, 0});
	}
      }
      else if(e.type == MotionNotify) {
	push_input({x_input_t::MOVE, 0, false, e.xmotion.x, e.xmotion.y});
      }
      else if((e.type == ButtonPress or e.type == ButtonRelease) and (e.xbutton.button == 1)) {
	/* one button: steer there first, then press */
	push_input({x_input_t::MOVE, 0, false, e.xbutton.x, e.xbutton.y});
	push_input({x_input_t::BUTTON, 0, e.type == ButtonPress, 0, 0});
      }
    }

    int mw = 0, mh = 0;
    if(not mac->fb_mode(mw, mh) or (mw > static_cast<int>(MAX_W)) or (mh > static_cast<int>(MAX_H))) {
      mw = 0;
    }
    if(mw != 0) {
      const uint32_t w = static_cast<uint32_t>(mw), h = static_cast<uint32_t>(mh);
      if(w != x.w or h != x.h) {
	x_resize(&x, &cur, w, h);
	full = true;
      }
      if(bar) {
	bar_copy(shadow.data(), bar, VRAM_SIZE);
      }
      else {
	cache_inval(vram, VRAM_SIZE);
      }
      for(uint32_t y = 0; y < h; y++) {
	mac->fb_row(static_cast<int>(y), &cur[y * w], vram, true);
      }
      uint32_t y0 = 0, y1 = h - 1;
      if(not full) {
	while(y0 < h and memcmp(&cur[y0 * w], &prev[y0 * w], w * 4) == 0) {
	  y0++;
	}
	while(y1 > y0 and memcmp(&cur[y1 * w], &prev[y1 * w], w * 4) == 0) {
	  y1--;
	}
      }
      if(y0 < h) {
	XPutImage(x.dpy, x.win, x.gc, x.img, 0, y0, 0, y0, w, y1 - y0 + 1);
	XFlush(x.dpy);
	memcpy(&prev[y0 * w], &cur[y0 * w], static_cast<size_t>(y1 - y0 + 1) * w * 4);
      }
      full = false;
    }
    next.tv_nsec += FRAME_NS;
    if(next.tv_nsec >= 1000000000L) {
      next.tv_sec++;
      next.tv_nsec -= 1000000000L;
    }
    clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &next, nullptr);
  }
  if(x.img != nullptr) {
    x.img->data = nullptr;
    XDestroyImage(x.img);
  }
  XCloseDisplay(x.dpy);
}

bool x_display_start(const std::string &disp, const mac_board_t *mac, uint64_t vram_pa,
		     const uint8_t *vram_bar) {
  void *v = nullptr;
  if(vram_bar == nullptr) {
    const int fd = open("/dev/mem", O_RDONLY);   /* not O_SYNC: cacheable */
    v = (fd < 0) ? MAP_FAILED : mmap(nullptr, VRAM_SIZE, PROT_READ, MAP_SHARED, fd, vram_pa);
    if(fd >= 0) {
      close(fd);
    }
    if(v == MAP_FAILED) {
      perror("kansas_arm: --display: mapping the VRAM");
      return false;
    }
  }
  x_win_t x;
  x.dpy = XOpenDisplay(disp.c_str());
  if(x.dpy == nullptr) {
    fprintf(stderr, "kansas_arm: cannot open X display %s\n", disp.c_str());
    return false;
  }
  const int scr = DefaultScreen(x.dpy);
  x.vis = DefaultVisual(x.dpy, scr);
  if(DefaultDepth(x.dpy, scr) != 24 or x.vis->red_mask != 0xff0000 or x.vis->blue_mask != 0xff) {
    fprintf(stderr, "kansas_arm: X display %s is not 24-bit RGB888\n", disp.c_str());
    XCloseDisplay(x.dpy);
    return false;
  }
  x.win = XCreateSimpleWindow(x.dpy, RootWindow(x.dpy, scr), 0, 0, 640, 480, 0, 0, BlackPixel(x.dpy, scr));
  XStoreName(x.dpy, x.win, "Kansas (Power Macintosh 8600)");
  XSelectInput(x.dpy, x.win, ExposureMask | KeyPressMask | KeyReleaseMask |
	       ButtonPressMask | ButtonReleaseMask | PointerMotionMask);
  XMapWindow(x.dpy, x.win);
  x.gc = DefaultGC(x.dpy, scr);
  g_stop = false;
  g_thr = std::thread(x_main, x, mac, static_cast<const uint8_t *>(v), vram_bar);
  fprintf(stderr, "kansas_arm: screen on X display %s\n", disp.c_str());
  return true;
}

void x_display_stop() {
  if(g_thr.joinable()) {
    g_stop = true;
    g_thr.join();
  }
}

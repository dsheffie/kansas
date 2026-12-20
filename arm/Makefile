# kansas_arm: the ARM side of Kansas on the Ultra96-v2 (build on the board).
# The board models are somerset's (sysboard.hh; mac_board etc, the somerset
# submodule); the window protocol is win_service.h, shared with kansas_core.
# Driver (the S00_AXI register mapping) is the ultra96v2_driver submodule
# (Kodiak's).  x_display (--display) needs Xlib.
SOMERSET ?= ../somerset
DRV ?= ../ultra96v2_driver
CXX ?= g++
OPT = -O2
CXXFLAGS = -std=c++17 -g $(OPT) -I. -I$(SOMERSET) -I$(DRV) -MMD
LIBS = -lboost_program_options -lX11 -lpthread
MAC_OBJ = mac_board.o mac_control.o mac_cuda.o mac_dbdma.o mac_escc.o mac_mace.o mac_scsi.o mac_53c94.o mac_swim3.o sparse_mem.o
OBJ = kansas_arm.o x_display.o driver.o $(MAC_OBJ)

kansas_arm: $(OBJ)
	$(CXX) $(CXXFLAGS) $(OBJ) $(LIBS) -o $@

%.o: %.cc
	$(CXX) $(CXXFLAGS) -c $<
%.o: $(DRV)/%.cc
	$(CXX) $(CXXFLAGS) -c $<
%.o: $(SOMERSET)/%.cc
	$(CXX) $(CXXFLAGS) -c $<

-include $(OBJ:.o=.d)

clean:
	rm -f kansas_arm *.o *.d

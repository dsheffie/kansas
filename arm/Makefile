# kansas_arm: the ARM side of Kansas on the Ultra96-v2 (build on the board).
# The board models are powermac-sim's (mac_board etc, the powermac-sim
# submodule, GPL-3.0-or-later: kansas_arm and kansas_f2 are GPL combined works);
# sysboard.hh and the window protocol, win_service.h, are somerset's.
# Driver (the S00_AXI register mapping) is the ultra96v2_driver submodule
# (Kodiak's).  x_display (--display) needs Xlib.
SOMERSET ?= ../somerset
MAC ?= ../powermac-sim
DRV ?= ../ultra96v2_driver
CXX ?= g++
OPT = -O2
CXXFLAGS = -std=c++17 -g $(OPT) -I. -I$(SOMERSET) -I$(MAC) -I$(DRV) -MMD
LIBS = -lboost_program_options -lX11 -lpthread
MAC_OBJ = mac_board.o mac_control.o mac_cuda.o mac_dbdma.o mac_escc.o mac_mace.o mac_scsi.o mac_53c94.o mac_swim3.o sparse_mem.o
# `make F2=1` -> kansas_f2, the AWS F2 host build: registers through the CL's OCL
# BAR, DRAM through PCIS (f2_pci.hh), no kernel module.  Run as root on an F2
# instance with the Kansas AFI loaded.  Its objects go to f2_obj/, so the two
# builds never share an object compiled with the other's defines.
ifneq ($(F2),)
CXXFLAGS += -DKANSAS_F2
B = f2_obj/
OBJ = $(addprefix $(B),kansas_arm.o x_display.o $(MAC_OBJ))
TARGET = kansas_f2
else
B =
OBJ = kansas_arm.o x_display.o driver.o $(MAC_OBJ)
TARGET = kansas_arm
endif

$(TARGET): $(OBJ)
	$(CXX) $(CXXFLAGS) $(OBJ) $(LIBS) -o $@

$(B)%.o: %.cc
	@mkdir -p $(dir $@)
	$(CXX) $(CXXFLAGS) -c $< -o $@
$(B)%.o: $(DRV)/%.cc
	@mkdir -p $(dir $@)
	$(CXX) $(CXXFLAGS) -c $< -o $@
$(B)%.o: $(SOMERSET)/%.cc
	@mkdir -p $(dir $@)
	$(CXX) $(CXXFLAGS) -c $< -o $@
$(B)%.o: $(MAC)/%.cc
	@mkdir -p $(dir $@)
	$(CXX) $(CXXFLAGS) -c $< -o $@

-include $(OBJ:.o=.d)

clean:
	rm -rf kansas_arm kansas_f2 *.o *.d f2_obj

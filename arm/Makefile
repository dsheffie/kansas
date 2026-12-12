# kansas_arm: the ARM side of Kansas on the Ultra96-v2 (build on the board).
# The board model is somerset's (sysboard.hh, the somerset submodule); the window
# protocol is win_service.h, shared with kansas_core.  Driver (the S00_AXI
# register mapping) is the ultra96v2_driver submodule (Kodiak's).
SOMERSET ?= ../somerset
DRV ?= ../ultra96v2_driver
CXX ?= g++
OPT = -O2
CXXFLAGS = -std=c++17 -g $(OPT) -I. -I$(SOMERSET) -I$(DRV) -MMD
LIBS = -lboost_program_options
OBJ = kansas_arm.o driver.o

kansas_arm: $(OBJ)
	$(CXX) $(CXXFLAGS) $(OBJ) $(LIBS) -o $@

%.o: %.cc
	$(CXX) $(CXXFLAGS) -c $<
%.o: $(DRV)/%.cc
	$(CXX) $(CXXFLAGS) -c $<

-include $(OBJ:.o=.d)

clean:
	rm -f kansas_arm *.o *.d

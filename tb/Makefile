# kansas_core: the Kansas SoC co-sim -- kansas_soc (../rtl) + the somerset core
# (the ../somerset submodule) under somerset's top.cc built with -DKANSAS_SOC,
# with the golden ISS compiled from the submodule and the Mac board models from
# the ../powermac-sim submodule (GPL-3.0-or-later: kansas_core and the *_tb
# binaries are GPL combined works; the RTL is not derived from them).
# Verilated with --prefix Vcore_l1d_l1i, so top.cc drives it as it drives the
# bare core.
#
# The core is built in the FPGA's configuration (../sv2v_defines, as
# gen_kansas_fpga.sh); KNOBS= (empty) gives machine.vh's defaults.
#
#   make            -> kansas_core
#   make clean
UNAME_S = $(shell uname -s)

SOM = ../somerset
MAC ?= ../powermac-sim
RTL = ../rtl

OBJ = top.o verilated.o verilated_vcd_c.o loadelf.o interpret.o mac_board.o mac_cuda.o mac_dbdma.o mac_scsi.o mac_53c94.o mac_control.o mac_swim3.o mac_mace.o mac_escc.o fp_iss.o disassemble.o helper.o sparse_mem.o

SV_SRC = $(wildcard $(RTL)/*.sv) $(wildcard $(SOM)/*.sv) $(wildcard $(SOM)/*.vh)

KNOBS ?= $(shell cat ../sv2v_defines)
VFLAGS_EXTRA += $(addprefix +define+,$(KNOBS))

ifeq ($(UNAME_S),Linux)
	CXX = clang++-16 -flto
	MAKE = make
	VERILATOR_ROOT_DIR = /home/dsheffie/local/share/verilator
	VERILATOR = /home/dsheffie/local/bin/verilator
	EXTRA_LD = -lcapstone -lboost_program_options -lboost_serialization
endif

ifeq ($(UNAME_S),Darwin)
	CXX = clang++ -I/opt/local/include -flto
	MAKE = make
	VERILATOR_ROOT_DIR = /Users/dsheffie/local/share/verilator
	VERILATOR = /Users/dsheffie/local/bin/verilator
	EXTRA_LD = -L/opt/local/lib -lboost_program_options-mt -lboost_serialization-mt -lcapstone
endif

VERILATOR_SRC = $(VERILATOR_ROOT_DIR)/include/verilated.cpp
VERILATOR_VCD = $(VERILATOR_ROOT_DIR)/include/verilated_vcd_c.cpp
VERILATOR_INC = $(VERILATOR_ROOT_DIR)/include
VERILATOR_DPI_INC = $(VERILATOR_ROOT_DIR)/include/vltstd/

OPT = -O3 -g -std=c++14
CXXFLAGS = -std=c++11 -g $(OPT) -I. -I$(SOM) -I$(MAC) -I$(VERILATOR_INC) -I$(VERILATOR_DPI_INC) -DKANSAS_SOC
LIBS = $(EXTRA_LD) -lpthread

# Berkeley SoftFloat-3 (somerset's softfloat submodule)
SF_BUILD = $(SOM)/softfloat/build/Linux-x86_64-GCC
SF_LIB   = $(SF_BUILD)/softfloat.a
CXXFLAGS += -I$(SOM)/softfloat/source/include

# keep the checker ISS in step with machine.vh (somerset's own flags)
include $(SOM)/iss_flags.mk
$(filter-out verilated.o verilated_vcd_c.o,$(OBJ)): $(SOM)/machine.vh

# STORE_CHECK=1: the co-sim store check (l1d.sv wr_log vs the ISS's store stream)
ifeq ($(STORE_CHECK),1)
CXXFLAGS += -DSTORE_CHECK
VFLAGS_EXTRA += +define+ENABLE_STORE_CHECK
endif

.PHONY : all clean

all: kansas_core dbdma_tb gc_tb scsi_tb

$(SF_LIB):
	$(MAKE) -C $(SF_BUILD)

kansas_core : $(OBJ) obj_kansas/Vcore_l1d_l1i__ALL.a $(SF_LIB)
	$(CXX) $(CXXFLAGS) $(OBJ) obj_kansas/Vcore_l1d_l1i__ALL.a $(SF_LIB) $(LIBS) -o $@

top.o: $(SOM)/top.cc obj_kansas/Vcore_l1d_l1i__ALL.a
	$(CXX) -MMD $(CXXFLAGS) -Iobj_kansas -c $< -o $@

%.o: $(SOM)/%.cc
	$(CXX) -MMD $(CXXFLAGS) -c $< -o $@

%.o: $(MAC)/%.cc
	$(CXX) -MMD $(CXXFLAGS) -c $< -o $@

verilated.o: $(VERILATOR_SRC)
	$(CXX) -MMD $(CXXFLAGS) -c $<

verilated_vcd_c.o: $(VERILATOR_VCD)
	$(CXX) -MMD $(CXXFLAGS) -c $<

$(RTL)/kansas_soc.sv : $(SOM)/core_l1d_l1i.sv $(RTL)/kansas_soc.tmpl $(RTL)/gen_kansas_soc.py
	python3 $(RTL)/gen_kansas_soc.py $(SOM)/core_l1d_l1i.sv $(RTL)/kansas_soc.tmpl > $@

obj_kansas/Vcore_l1d_l1i__ALL.a : $(SV_SRC) ../sv2v_defines
	$(VERILATOR) -cc $(RTL)/kansas_soc.sv -y $(RTL) -y $(SOM) +incdir+$(RTL) +incdir+$(SOM) --top-module kansas_soc --prefix Vcore_l1d_l1i --Mdir obj_kansas +define+KANSAS_SOC +define+PIPETRACE +define+ENABLE_TLB_MIRROR $(VFLAGS_EXTRA)
	$(MAKE) OPT_FAST="-O3 -flto" -C obj_kansas -f Vcore_l1d_l1i.mk

# dbdma_tb: dbdma_engine.sv against the reference engine, mac_dbdma.cc (random)
TB_OBJ = interpret.o mac_board.o mac_cuda.o mac_dbdma.o mac_scsi.o mac_53c94.o mac_control.o mac_swim3.o mac_mace.o mac_escc.o fp_iss.o disassemble.o loadelf.o helper.o sparse_mem.o verilated.o

obj_dbdma/Vdbdma_engine__ALL.a : $(RTL)/dbdma_engine.sv $(RTL)/soc.vh $(SOM)/machine.vh
	$(VERILATOR) -cc $< +incdir+$(RTL) +incdir+$(SOM) --top-module dbdma_engine --Mdir obj_dbdma
	$(MAKE) OPT_FAST="-O3 -flto" -C obj_dbdma -f Vdbdma_engine.mk

dbdma_tb : dbdma_tb.cc $(MAC)/dbdma_rtl.hh $(TB_OBJ) obj_dbdma/Vdbdma_engine__ALL.a $(SF_LIB)
	$(CXX) $(CXXFLAGS) -Iobj_dbdma $< $(TB_OBJ) obj_dbdma/Vdbdma_engine__ALL.a $(SF_LIB) $(LIBS) -o $@

# gc_tb: gc_intc.sv against the board model's interrupt controller (random)
obj_gc/Vgc_intc__ALL.a : $(RTL)/gc_intc.sv
	$(VERILATOR) -cc $< --top-module gc_intc --Mdir obj_gc
	$(MAKE) OPT_FAST="-O3 -flto" -C obj_gc -f Vgc_intc.mk

gc_tb : gc_tb.cc $(MAC)/gc_rtl.hh $(TB_OBJ) obj_gc/Vgc_intc__ALL.a $(SF_LIB)
	$(CXX) $(CXXFLAGS) -Iobj_gc $< $(TB_OBJ) obj_gc/Vgc_intc__ALL.a $(SF_LIB) $(LIBS) -o $@

# scsi_tb: the RTL 53C94 and its DMA channel (curio_scsi.sv) against the board
# model's, mac_53c94.cc on mac_dbdma.cc (random).  Select timeouts are 1/256
obj_scsi/Vcurio_scsi__ALL.a : $(RTL)/curio_scsi.sv $(RTL)/curio_regs.sv $(RTL)/ncr53c94.sv $(RTL)/dbdma_engine.sv $(RTL)/gc_sound.sv $(RTL)/soc.vh $(SOM)/machine.vh
	$(VERILATOR) -cc $< -y $(RTL) +incdir+$(RTL) +incdir+$(SOM) -GSEL_DIV=256 --public-flat-rw --top-module curio_scsi --Mdir obj_scsi
	$(MAKE) OPT_FAST="-O3 -flto" -C obj_scsi -f Vcurio_scsi.mk

scsi_tb : scsi_tb.cc $(MAC)/scsi_rtl.hh $(TB_OBJ) obj_scsi/Vcurio_scsi__ALL.a $(SF_LIB)
	$(CXX) $(CXXFLAGS) -Iobj_scsi $< $(TB_OBJ) obj_scsi/Vcurio_scsi__ALL.a $(SF_LIB) $(LIBS) -o $@

-include $(OBJ:.o=.d) $(TB_OBJ:.o=.d)

clean:
	rm -rf kansas_core dbdma_tb gc_tb scsi_tb $(OBJ) $(TB_OBJ) $(OBJ:.o=.d) $(TB_OBJ:.o=.d) obj_kansas obj_dbdma obj_gc obj_scsi

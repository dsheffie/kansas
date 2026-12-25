# sst1ex: the SST-1 card in the Mac ISS, bare metal.  Loaded into RAM (it carries
# a bus trace that is larger than a ROM), so it runs on ppc_iss only.
#   make check      replays both of sst1ref's traces and compares every frame
SOM = ../../somerset
ISS = $(SOM)/ppc_iss
CXX = clang++
CXXFLAGS = --target=powerpc-unknown-elf -mcpu=604 -O2 -ffreestanding -fno-builtin -nostdlib \
	-msoft-float -fno-exceptions -fno-rtti -fno-pic -std=c++17 -Wall -Wextra

all: randtri.elf textri.elf

%.bin: $(SOM)/sst1ref/traces/%.vtr mktrace.py
	python3 -I mktrace.py $< $@

%.elf: start.S sst1ex.o link.ld %.bin
	$(CXX) $(CXXFLAGS) -DTRACE='"$*.bin"' -c start.S -o start_$*.o
	ld.lld -T link.ld -o $@ start_$*.o sst1ex.o

sst1ex.o: sst1ex.c
	$(CXX) $(CXXFLAGS) -x c++ -c $< -o $@

# --mac wants a ROM image; nothing in it runs
blank.rom:
	head -c 4194304 /dev/zero > $@

check: check_randtri check_textri

check_%: %.elf blank.rom
	rm -rf out_$* && mkdir out_$*
	$(ISS) --mac blank.rom -f $< --sst1 --sst1-dump out_$* -m 60000000 > out_$*/serial.txt 2> out_$*/log.txt || true
	tr -d '\r' < out_$*/serial.txt
	grep -q 'SST1EX PASS' out_$*/serial.txt
	python3 -I cmpframes.py $(SOM)/sst1ref/traces/$*.vtr out_$*

clean:
	rm -rf *.o *.elf *.bin blank.rom out_randtri out_textri

.PRECIOUS: %.bin %.elf
.PHONY: all check clean

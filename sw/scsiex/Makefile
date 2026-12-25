# scsiex: a bare-metal SCSI exerciser for Kansas, packaged as a 4 MB "ROM" for --mac.
#   make IMG=/path/to/disk.img      (expect.h holds that image's checksums)
#   ppc_iss / kansas_arm / kansas_f2 --mac scsiex.rom --hd COPY_OF_IMG
# clang/lld for powerpc-unknown-elf.
CXX = clang++
CXXFLAGS = --target=powerpc-unknown-elf -mcpu=604 -O2 -ffreestanding -fno-builtin -nostdlib \
	-msoft-float -fno-exceptions -fno-rtti -fno-pic -std=c++17 -Wall -Wextra
OBJS = start.o scsiex.o

scsiex.rom: scsiex.elf
	llvm-objcopy -O binary scsiex.elf scsiex.bin
	python3 -I mkrom.py scsiex.bin $@

scsiex.elf: $(OBJS) link.ld
	ld.lld -T link.ld -o $@ $(OBJS)

expect.h: mkexpect.py
	@test -n "$(IMG)" || (echo "make IMG=<disk image>: expect.h needs the image the test will read" && false)
	python3 -I mkexpect.py $(IMG) > $@

scsiex.o: scsiex.c expect.h

%.o: %.S
	$(CXX) $(CXXFLAGS) -c $< -o $@

%.o: %.c
	$(CXX) $(CXXFLAGS) -x c++ -c $< -o $@

clean:
	rm -f *.o scsiex.elf scsiex.bin scsiex.rom expect.h

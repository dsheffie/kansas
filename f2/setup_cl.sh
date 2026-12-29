#!/bin/bash
# setup_cl.sh <aws-fpga checkout>
#
# (Re)creates hdk/cl/examples/cl_kansas in an aws-fpga checkout: AWS's own
# CL_TEMPLATE (build scripts, constraints, testbench hooks -- Amazon Software
# License, so they stay in the aws-fpga tree and are not copied into kansas;
# the one exception is the sh_ddr instance in f2/design/cl_kansas.sv, whose
# port hookup follows the template's)
# plus kansas's sources:
#   f2/design/*        the F2 top level and clock-crossing logic (henry's f2/design)
#   ip_hdl/*.v         the Ultra96 AXI wrapper (built with KANSAS_F2 defined)
#   mipscore.v         kansas_soc + the somerset core, sv2v-converted exactly as
#                      gen_kansas_fpga.sh does (FPGA KANSAS_SOC + sv2v_defines)
#   f2/verif/tests/*   XSIM tests for the AWS testbench
#   f2/constraints/*   timing constraints for the clock crossings
# KANSAS_TEST_ELF=<elf> also writes that program's DDR image (verif/mkimg.py)
# into verif/boot for cl_kansas_hello_test.
# Derived from henry's f2/setup_cl.sh (same author), including its two synth
# script fixes (the DDR4 and AXI clock converter IP reads).
set -eu
F2="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$F2")"
SOM="$ROOT/somerset"
AWS="$(cd "${1:?usage: setup_cl.sh <aws-fpga checkout>}" && pwd)"
EX="$AWS/hdk/cl/examples"
CL="$EX/cl_kansas"
[ -e "$SOM/core_l1d_l1i.sv" ] || { echo "setup_cl: no core in $SOM: git submodule update --init" >&2; exit 1; }

[ -f "$EX/create_new_cl.py" ] || { echo "setup_cl: $EX/create_new_cl.py not found" >&2; exit 1; }
if [ -d "$CL" ]; then
  rm -rf "${CL:?}"
fi
( cd "$EX" && python3 create_new_cl.py --new_cl_name cl_kansas )

# our top level replaces the template's
rm -f "$CL/design/cl_kansas.sv" "$CL/design/cl_kansas_defines.vh" "$CL/verif/tests/cl_kansas_base_test.sv"
cp "$F2"/design/* "$CL/design/"
cp "$ROOT"/ip_hdl/axi_is_the_worst_v1_0.v "$ROOT"/ip_hdl/axi_is_the_worst_v1_0_S00_AXI.v "$CL/design/"
cp "$F2"/verif/tests/* "$CL/verif/tests/"
# a make target per test (the template lists only its base test)
for t in "$F2"/verif/tests/*.sv; do
  t=$(basename "$t" .sv)
  if ! grep -q "^$t:" "$CL/verif/scripts/Makefile.tests"; then
    printf '\n%s: TEST=%s\n%s: all\n' "$t" "$t" "$t" >> "$CL/verif/scripts/Makefile.tests"
  fi
done
# clock-crossing constraints (the template's user timing file is empty)
cp "$F2"/constraints/cl_timing_user.xdc "$CL/build/constraints/cl_timing_user.xdc"

# KANSAS_CLK_MHZ=<MHz> (default 100): the MMCM clock (cl_kansas.sv) and every
# clock-derived constant in the SoC (rtl/soc.vh TB_DIV, ncr53c94.sv,
# gc_sound.sv) from one number.  The 12.5 MHz timebase needs a multiple of 12.5 MHz,
# and the MMCM's 1 GHz VCO divide moves in 1/8 steps.
: "${KANSAS_CLK_MHZ:=100}"
if [ $(( KANSAS_CLK_MHZ * 2 % 25 )) -ne 0 ] || [ $(( 8000 % KANSAS_CLK_MHZ )) -ne 0 ]; then
  echo "setup_cl: KANSAS_CLK_MHZ=$KANSAS_CLK_MHZ: needs a multiple of 12.5 MHz that 1 GHz divides in 1/8 steps (100, 125)" >&2
  exit 1
fi

# kansas_soc + somerset -> one Verilog file, the conversion gen_kansas_fpga.sh runs
: "${SV2V_DEFINES=$(cat "$ROOT/sv2v_defines" 2>/dev/null)}"
DEFS="-DKANSAS_CLK_MHZ=$KANSAS_CLK_MHZ"
for d in $SV2V_DEFINES; do
  DEFS="$DEFS -D$d"
done
OUT="$CL/design/mipscore.v"
# rtl/soc.vh first: it sets the core knobs the board decides (gen_kansas_fpga.sh)
sv2v -I"$SOM" -I"$ROOT/rtl" -DFPGA -DKANSAS_SOC $DEFS "$ROOT"/rtl/soc.vh "$SOM"/*.sv "$ROOT"/rtl/*.sv > "$OUT"
[ -s "$OUT" ] || { echo "setup_cl: sv2v produced no mipscore.v" >&2; exit 1; }
if grep -q 'import "DPI-C"' "$OUT"; then
  echo "setup_cl: a DPI import reached the netlist" >&2
  exit 1
fi
# sv2v drops begin/end around single statements; XSIM 2025.1 miscompiles some
# bare ifs (xsim_begin_end.py), so put them back
python3 "$F2"/xsim_begin_end.py "$OUT"

# KANSAS_F2 selects the F2 memory master inside the wrapper: define it for
# simulation and synthesis
for f in "$CL"/verif/scripts/top.*.f; do
  sed -i "s/^-define CL_NAME=cl_kansas\$/-define CL_NAME=cl_kansas\n-define KANSAS_F2\n-define KANSAS_CLK_MHZ=$KANSAS_CLK_MHZ/" "$f"
done
sed -i "s/-verilog_define XSDB_SLV_DIS/-verilog_define XSDB_SLV_DIS -verilog_define KANSAS_F2 -verilog_define KANSAS_CLK_MHZ=$KANSAS_CLK_MHZ/" \
  "$CL/build/scripts/synth_cl_kansas.tcl"
# sh_ddr instantiates the DDR4 controller IP: read it the way cl_mem_perf does (the
# template leaves every read_ip commented, and XSIM never notices: it uses a DDR model)
sed -i 's|^# read_ip ${HDK_IP_SRC_DIR}/cl_ddr4_32g/cl_ddr4_32g.xci$|read_ip [ list \\\n  ${HDK_IP_SRC_DIR}/cl_ddr4_32g/cl_ddr4_32g.xci \\\n  ${HDK_IP_SRC_DIR}/cl_ddr4_32g_ap/cl_ddr4_32g_ap.xci \\\n  ${HDK_IP_SRC_DIR}/cl_ddr4/cl_ddr4.xci \\\n  ${HDK_IP_SRC_DIR}/cl_ddr4_64g_ap/cl_ddr4_64g_ap.xci\n]|' \
  "$CL/build/scripts/synth_cl_kansas.tcl"
grep -q "^read_ip \[ list" "$CL/build/scripts/synth_cl_kansas.tcl" || { echo "setup_cl: failed to enable the DDR4 IP in the synth script" >&2; exit 1; }
# sh_ddr also instantiates the AXI clock converter IP.  Without it synthesis dies inside
# the encrypted sh_ddr ("Error generated from encrypted envelope")
sed -i 's|^# read_ip ${HDK_IP_SRC_DIR}/cl_axi_clock_converter/cl_axi_clock_converter.xci$|read_ip ${HDK_IP_SRC_DIR}/cl_axi_clock_converter/cl_axi_clock_converter.xci|; s|^# read_ip ${HDK_IP_SRC_DIR}/cl_axi_clock_converter_light/cl_axi_clock_converter_light.xci$|read_ip ${HDK_IP_SRC_DIR}/cl_axi_clock_converter_light/cl_axi_clock_converter_light.xci|' \
  "$CL/build/scripts/synth_cl_kansas.tcl"
[ "$(grep -c '^read_ip ${HDK_IP_SRC_DIR}/cl_axi_clock_converter' "$CL/build/scripts/synth_cl_kansas.tcl")" = 2 ] || { echo "setup_cl: failed to enable the AXI clock converter IP in the synth script" >&2; exit 1; }
grep -q KANSAS_F2 "$CL/verif/scripts/top.xsim.f" || { echo "setup_cl: failed to add KANSAS_F2 to top.xsim.f" >&2; exit 1; }
grep -q KANSAS_F2 "$CL/build/scripts/synth_cl_kansas.tcl" || { echo "setup_cl: failed to add KANSAS_F2 to the synth script" >&2; exit 1; }

if [ -n "${KANSAS_TEST_ELF:-}" ]; then
  python3 "$F2/verif/mkimg.py" "$KANSAS_TEST_ELF" "$CL/verif/boot"
fi

grep -q "KANSAS_CLK_MHZ=$KANSAS_CLK_MHZ" "$CL/build/scripts/synth_cl_kansas.tcl" || { echo "setup_cl: failed to add KANSAS_CLK_MHZ to the synth script" >&2; exit 1; }

echo "setup_cl: $CL ready at $KANSAS_CLK_MHZ MHz (kansas @ $(git -C "$ROOT" rev-parse --short HEAD)$(git -C "$ROOT" diff --quiet || echo '+'), somerset @ $(git -C "$SOM" rev-parse --short HEAD))"

#!/usr/bin/env bash
# gen_kansas_fpga.sh -- regenerate hdl/mipscore.v, the one Verilog file the
# ultra96v2-kansas "axi_is_the_worst" IP synthesizes (the IP is Kodiak's,
# whose component.xml lists mipscore.v: the name is kept so it never needs
# re-packaging), from the Kansas SoC (rtl/*.sv) and the somerset core (the
# somerset submodule, as pinned) via sv2v with KANSAS_SOC defined.  Then
# copies the AXI wrapper (ip_hdl/*.v, Kodiak's with kansas_soc in kodiak_soc's
# place) next to it.
#
# Then synth with ~/fpga/ultra96v2-kansas/rebuild_kansas.tcl (Vivado batch):
#   vivado -mode batch -source ~/fpga/ultra96v2-kansas/rebuild_kansas.tcl -tclargs impl_1
set -eu
ROOT="$(cd "$(dirname "$0")" && pwd)"
SOM="$ROOT/somerset"
HDL="$ROOT/hdl"
[ -d "$HDL" ] || { echo "[gen_kansas_fpga] ERROR: $HDL (symlink to the IP's hdl dir) missing" >&2; exit 1; }
[ -e "$SOM/core_l1d_l1i.sv" ] || { echo "[gen_kansas_fpga] ERROR: no core: git submodule update --init" >&2; exit 1; }
echo "[gen_kansas_fpga] kansas @ $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null)$(git -C "$ROOT" diff --quiet 2>/dev/null || echo ' +local changes')"
echo "[gen_kansas_fpga] somerset @ $(git -C "$SOM" rev-parse --short HEAD)$(git -C "$SOM" diff --quiet || echo ' +local changes') -- $(git -C "$SOM" log -1 --format=%s | cut -c1-60)"

CORE=$(cd "$SOM" && ls *.sv | sed "s#^#$SOM/#")
OUT="$(mktemp)"
# The core's shipping configuration (ROB, scheduler and LSU sizes, L2 shape, L1D
# miss engines) is sv2v_defines, Kodiak's: without it the build gets
# machine.vh's small defaults (ROB 16, LSU 6, direct-mapped L2).  The env
# overrides the file.  tb/Makefile simulates the same configuration.
: "${SV2V_DEFINES=$(cat "$ROOT/sv2v_defines" 2>/dev/null)}"
echo "[gen_kansas_fpga] sv2v extra defines: ${SV2V_DEFINES:-<none>}"
DEFS=""
for d in $SV2V_DEFINES; do
  DEFS="$DEFS -D$d"
done
# rtl/soc.vh first: it sets the core knobs the board decides before machine.vh
# fills in defaults (the core files are listed ahead of the SoC's)
sv2v -I"$SOM" -I"$ROOT/rtl" -DFPGA -DKANSAS_SOC $DEFS "$ROOT"/rtl/soc.vh $CORE "$ROOT"/rtl/*.sv > "$OUT"
[ -s "$OUT" ] || { echo "[gen_kansas_fpga] ERROR: empty sv2v output" >&2; exit 1; }
if grep -q 'import "DPI-C"' "$OUT"; then
  echo "[gen_kansas_fpga] ERROR: a DPI import reached the FPGA netlist" >&2
  exit 1
fi
cp "$OUT" "$HDL/mipscore.v"
rm -f "$OUT"
cp "$ROOT"/ip_hdl/*.v "$HDL"/
echo "[gen_kansas_fpga] wrote hdl/mipscore.v ($(wc -c < "$HDL/mipscore.v") bytes, $(grep -c '^module' "$HDL/mipscore.v") modules) + $(ls "$ROOT"/ip_hdl/*.v | wc -l) wrapper files"

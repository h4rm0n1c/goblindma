#!/usr/bin/env bash
# Video DMA edge (hardware/goblindma/rtl) against the root-port/HIP model, with a
# behavioural 200 MHz engine and 125 MHz control domain. Verilator only (the
# model uses associative arrays). The RTL itself is also elaborated by Icarus.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"
for tool in verilator iverilog; do need "$tool"; done
sim_jobs=${SIM_JOBS:-8}
[[ "$sim_jobs" =~ ^[0-9]+$ ]] && ((sim_jobs >= 1 && sim_jobs <= 16)) || die 'SIM_JOBS must be 1..16'
out=$(build_dir goblindma-edge)
rtl=("$REPO"/hardware/goblindma/rtl/*.sv "$REPO/hardware/platform/rtl/async_fifo.sv" "$REPO/hardware/platform/rtl/word_mirror_cdc.sv")
bench=("$REPO/tests/goblindma/goblindma_edge_tb.sv" "$REPO/tests/goblindma/goblindma_hip_bfm.sv")
verilator --lint-only -Wall -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-PINCONNECTEMPTY \
    --top-module goblindma_edge "${rtl[@]}" > "$out/lint.log" 2>&1 || { cat "$out/lint.log"; die 'goblindma_edge lint failed'; }
iverilog -g2012 -s goblindma_edge -o "$out/icarus-elab" "${rtl[@]}" > "$out/icarus-elab.log" 2>&1 \
    || { cat "$out/icarus-elab.log"; die 'goblindma_edge Icarus elaboration failed'; }
for cfg in "256 64" "128 128" "512 64"; do
    read -r mps rcb <<<"$cfg"
    tag="mps${mps}-rcb${rcb}"
    verilator --binary -j "$sim_jobs" --timing -Wno-fatal --top-module goblindma_edge_tb \
        -GMPS="$mps" -GRCB="$rcb" --Mdir "$out/obj-$tag" -o goblindma-edge-test \
        "${bench[@]}" "${rtl[@]}" > "$out/verilator-build-$tag.log" 2>&1 || {
        cat "$out/verilator-build-$tag.log"; die "goblindma_edge Verilator build failed ($tag)";
    }
    "$out/obj-$tag/goblindma-edge-test" +verilator+seed+11 | tee "$out/verilator-$tag.log" | grep -E 'ERROR|PASS|phase ok' || true
    grep -q "^GOBLINDMA_EDGE_PASS mps=$mps rcb=$rcb " "$out/verilator-$tag.log" || die "goblindma_edge test failed ($tag)"
done
printf 'Evidence: %s\n' "$out"

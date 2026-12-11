#!/usr/bin/env bash
# Self-test of the video DMA root-port/HIP model (tests/goblindma/goblindma_hip_bfm.sv).
# Verilator only: the model uses associative arrays, which Icarus 12 lacks.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"
need verilator
sim_jobs=${SIM_JOBS:-8}
[[ "$sim_jobs" =~ ^[0-9]+$ ]] && ((sim_jobs >= 1 && sim_jobs <= 16)) || die 'SIM_JOBS must be 1..16'
out=$(build_dir goblindma-hip-bfm)
rtl="$REPO/hardware/platform/rtl/pcie_sv_if_rx.sv"
bfm="$REPO/tests/goblindma/goblindma_hip_bfm.sv"
bench="$REPO/tests/goblindma/goblindma_hip_bfm_selftest_tb.sv"
for cfg in "256 64" "128 128" "512 64"; do
    read -r mps rcb <<<"$cfg"
    tag="mps${mps}-rcb${rcb}"
    verilator --binary -j "$sim_jobs" --timing -Wno-fatal --top-module goblindma_hip_bfm_selftest_tb \
        -GMPS="$mps" -GRCB="$rcb" --Mdir "$out/obj-$tag" -o goblindma-hip-bfm-test \
        "$bench" "$bfm" "$rtl" > "$out/verilator-build-$tag.log" 2>&1 || {
        cat "$out/verilator-build-$tag.log"; die "goblindma_hip_bfm Verilator build failed ($tag)";
    }
    "$out/obj-$tag/goblindma-hip-bfm-test" +verilator+seed+7 | tee "$out/verilator-$tag.log"
    grep -q "^GOBLINDMA_HIP_BFM_PASS .* mps=$mps rcb=$rcb negatives=8" "$out/verilator-$tag.log" \
        || die "goblindma_hip_bfm self-test failed ($tag)"
done
printf 'Evidence: %s\n' "$out"

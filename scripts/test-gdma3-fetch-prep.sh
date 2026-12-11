#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"
out=$(build_dir gdma3-fetch-prep)
rtl="$REPO/hardware/goblindma/rtl/goblindma_channel.sv"
tb="$REPO/tests/goblindma/fetch_prep_tb.sv"
fifo="$REPO/hardware/platform/rtl/sync_fifo.sv"
iverilog -g2012 -s fetch_prep_tb -o "$out/real" "$rtl" "$fifo" "$tb" >"$out/compile.log" 2>&1
vvp -N "$out/real" | tee "$out/icarus.log"
grep -q '^FETCH_PREP_PASS ' "$out/icarus.log"
verilator --binary -j "${SIM_JOBS:-8}" --timing -Wno-fatal --top-module fetch_prep_tb \
    --Mdir "$out/obj" -o sim "$rtl" "$fifo" "$tb" >"$out/verilator-build.log" 2>&1
"$out/obj/sim" | tee "$out/verilator.log"
grep -q '^FETCH_PREP_PASS ' "$out/verilator.log"
sed 's/: en_q \&\& sq_avail/: sq_avail/' "$rtl" > "$out/mutant.sv"
iverilog -g2012 -s fetch_prep_tb -o "$out/mutant" "$out/mutant.sv" "$fifo" "$tb" >"$out/mutant-build.log" 2>&1
if vvp -N "$out/mutant" >"$out/mutant.log" 2>&1; then die 'fetch-preparation guard mutation survived'; fi
grep -q 'FETCH_PREP_FAIL.*addr=' "$out/mutant.log" || die 'fetch-preparation mutant failed for wrong reason'
printf 'FETCH_PREP_MUTANT_CAUGHT stale descriptor base\nEvidence: %s\n' "$out"

#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"
out=$(build_dir goblindma-three-clients)
rtl="$REPO/hardware/goblindma/rtl/goblindma_line_arbiter.sv"
tb="$REPO/tests/goblindma/three_line_clients_tb.sv"
iverilog -g2012 -s three_line_clients_tb -o "$out/real" "$rtl" "$tb" >"$out/compile.log" 2>&1
vvp -N "$out/real" | tee "$out/icarus.log"
grep -q '^THREE_LINE_CLIENTS_PASS' "$out/icarus.log"
verilator --binary -j "${SIM_JOBS:-8}" --timing -Wno-fatal --top-module three_line_clients_tb \
    --Mdir "$out/obj" -o sim "$rtl" "$tb" >"$out/verilator-build.log" 2>&1
"$out/obj/sim" | tee "$out/verilator.log"
grep -q '^THREE_LINE_CLIENTS_PASS' "$out/verilator.log"
for mutant in owner discard weight; do
    case "$mutant" in
        owner) sed 's/\.head(r_owner)/.head(unused_read_owner)/; s/wire r_owner, w_owner/wire unused_read_owner; wire r_owner = !unused_read_owner; wire w_owner/' "$rtl" >"$out/$mutant.sv" ;;
        discard) sed 's/(blocked || rd_ready\[1\])/(rd_ready[1])/' "$rtl" >"$out/$mutant.sv" ;;
        weight) sed "s/pol_en ? w_role : 8'd1/pol_en ? 8'd4 : 8'd1/" "$rtl" >"$out/$mutant.sv" ;;
    esac
    iverilog -g2012 -s three_line_clients_tb -o "$out/$mutant" "$out/$mutant.sv" "$tb" >"$out/$mutant-build.log" 2>&1
    if vvp -N "$out/$mutant" >"$out/$mutant.log" 2>&1; then die "$mutant mutation survived"; fi
    grep -q 'THREE_LINE_FAIL' "$out/$mutant.log" || { cat "$out/$mutant.log"; die "$mutant failed for wrong reason"; }
    printf 'THREE_LINE_MUTATION_CAUGHT %s: ' "$mutant"
    grep 'THREE_LINE_FAIL' "$out/$mutant.log" | head -1
done
printf 'PASS: three line clients, Icarus and Verilator, three mutations\nEvidence: %s\n' "$out"

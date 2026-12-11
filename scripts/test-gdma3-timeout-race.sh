#!/usr/bin/env bash
# Directed stale timeout versus re-grant check; runs only software simulation.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"
need iverilog
need vvp
out=$(build_dir gdma3-timeout-race)
rtl=()
for file in "$REPO"/hardware/goblindma/rtl/*.sv; do
    [[ "$file" == "$REPO/hardware/goblindma/rtl/goblindma_engine.sv" ]] || rtl+=("$file")
done
common=("$REPO/tests/goblindma/timeout_regrant_tb.sv" "${rtl[@]}"
        "$REPO/hardware/platform/rtl/async_fifo.sv"
        "$REPO/hardware/platform/rtl/word_mirror_cdc.sv"
        "$REPO/hardware/platform/rtl/sync_fifo.sv")
iverilog -g2012 -s timeout_regrant_tb -o "$out/real" \
    "$REPO/hardware/goblindma/rtl/goblindma_engine.sv" "${common[@]}" >"$out/real-build.log" 2>&1
vvp "$out/real" | tee "$out/real.log"
grep -q '^TIMEOUT_REGRANT_PASS ' "$out/real.log"
sed "/else scan_valid_q <=/,+3c\\        else scan_valid_q <= 1'b1;" \
    "$REPO/hardware/goblindma/rtl/goblindma_engine.sv" > "$out/goblindma_engine_mutant.sv"
iverilog -g2012 -s timeout_regrant_tb -o "$out/mutant" \
    "$out/goblindma_engine_mutant.sv" "${common[@]}" >"$out/mutant-build.log" 2>&1
if vvp "$out/mutant" >"$out/mutant.log" 2>&1; then
    die 'timeout mutant unexpectedly passed'
fi
grep -q 'stale scan timed out a re-granted tag' "$out/mutant.log" || die 'timeout mutant failed for an unexpected reason'
printf 'TIMEOUT_REGRANT_MUTANT_CAUGHT stale re-grant\nEvidence: %s\n' "$out"

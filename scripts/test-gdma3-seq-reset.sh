#!/usr/bin/env bash
# Directed reset/flush ordering test and a stage-bypass mutant; no hardware.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"
need iverilog
need vvp
out=$(build_dir gdma3-seq-reset)
common=("$REPO/tests/goblindma/seq_reset_pipeline_tb.sv"
        "$REPO/hardware/goblindma/rtl/goblindma_seq_in.sv"
        "$REPO/hardware/platform/rtl/sync_fifo.sv")
iverilog -g2012 -s seq_reset_pipeline_tb -o "$out/real" \
    "$REPO/hardware/goblindma/rtl/goblindma_channel.sv" "${common[@]}" >"$out/real-build.log" 2>&1
vvp "$out/real" | tee "$out/real.log"
grep -q '^SEQ_RESET_PIPELINE_PASS ' "$out/real.log"
sed 's/assign seq_flush = seq_flush_q;/assign seq_flush = state == S_RESET;/' \
    "$REPO/hardware/goblindma/rtl/goblindma_channel.sv" > "$out/goblindma_channel_mutant.sv"
iverilog -g2012 -s seq_reset_pipeline_tb -o "$out/mutant" \
    "$out/goblindma_channel_mutant.sv" "${common[@]}" >"$out/mutant-build.log" 2>&1
if vvp "$out/mutant" >"$out/mutant.log" 2>&1; then die 'sequencer mutant unexpectedly passed'; fi
grep -q 'flush preceded its registered reset stage' "$out/mutant.log" || die 'sequencer mutant failed for an unexpected reason'
printf 'SEQ_RESET_MUTANT_CAUGHT bypassed flush register\nEvidence: %s\n' "$out"

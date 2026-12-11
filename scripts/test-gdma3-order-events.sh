#!/usr/bin/env bash
# Interleaved completion/error accounting and a tag-match bypass mutant.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"
need iverilog
need vvp
out=$(build_dir gdma3-order-events)
common=("$REPO/tests/goblindma/order_events_pipeline_tb.sv" "$REPO/hardware/platform/rtl/sync_fifo.sv")
iverilog -g2012 -s order_events_pipeline_tb -o "$out/real" \
    "$REPO/hardware/goblindma/rtl/goblindma_channel.sv" "${common[@]}" >"$out/real-build.log" 2>&1
vvp "$out/real" | tee "$out/real.log"
grep -q '^ORDER_EVENTS_PIPELINE_PASS ' "$out/real.log"
sed 's/PF_WAIT: if (pf_gone_q) begin/PF_WAIT: if (gone_valid \&\& gone_tag == ptag) begin/' \
    "$REPO/hardware/goblindma/rtl/goblindma_channel.sv" > "$out/goblindma_channel_mutant.sv"
iverilog -g2012 -s order_events_pipeline_tb -o "$out/mutant" \
    "$out/goblindma_channel_mutant.sv" "${common[@]}" >"$out/mutant-build.log" 2>&1
if vvp "$out/mutant" >"$out/mutant.log" 2>&1; then die 'order event mutant unexpectedly passed'; fi
grep -q 'prefetch error bypassed registered match' "$out/mutant.log" || die 'order event mutant failed for an unexpected reason'
printf 'ORDER_EVENTS_MUTANT_CAUGHT bypassed prefetch match\nEvidence: %s\n' "$out"

#!/usr/bin/env bash
# libgoblindma (host/linux/libgoblindma) build and offline selftest against its software
# card model. Host only: no device access, no hardware.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"
out=$(build_dir libgoblindma)
src="$REPO/host/linux/libgoblindma"
cc -std=c11 -Wall -Wextra -Werror -O2 "$src/goblindma.c" "$src/goblindma_model.c" "$src/goblindma-tool.c" \
    -o "$out/goblindma-tool"
"$out/goblindma-tool" --selftest
# Both directions at once (--duplex) against the model, both placements.
"$out/goblindma-tool" --duplex-model 262144 other
"$out/goblindma-tool" --duplex-model 262144 same
# 2.5 line policy through the tool: batching and the explicit v1.5 setting.
# Without a policy the library applies its default, batching 4/8.
"$out/goblindma-tool" --duplex-model 262144 other | grep -q '^GOBLINDMA_ARB policy=batch batch=4 idle=8 '
"$out/goblindma-tool" --duplex-model 262144 other 4,8 | grep -q '^GOBLINDMA_ARB policy=batch batch=4 idle=8 '
"$out/goblindma-tool" --duplex-model 262144 same v15 | grep -q '^GOBLINDMA_ARB policy=v15 '
# Independent weights through the tool, including range rejection.
"$out/goblindma-tool" --duplex-model 262144 other 8,8,1,8 | grep -q 'weights=8/8/1$'
if "$out/goblindma-tool" --duplex-model 262144 other 8,8,129,8 >/dev/null 2>&1; then die 'invalid role weight accepted'; fi
# Phase C sequencer card test (--seq-live) against the model.
"$out/goblindma-tool" --seq-model 16 | grep -q '^GOBLINDMA_SEQ_LIVE_PASS '
# Lean-validation fault tests (--faults) against the model.
"$out/goblindma-tool" --faults-model 2>/dev/null | grep -q '^GOBLINDMA_FAULTS_PASS checks=9 msi=1 '
# Platform event interrupt (2.5 step 6): self-test events, one MSI each, silence when off.
"$out/goblindma-tool" --events-model | grep -q '^GOBLINDMA_EVENTS_PASS checks=135 msi=23 ' || die 'events model test failed'
# PR shell loader (unpublished PR shell): load with DMA during the freeze, failure, hold, busy.
"$out/goblindma-tool" --pr-model 2>/dev/null | grep -q '^GOBLINDMA_PR_PASS checks=27 role=0x524f4c42 trips=5 words=40000 ' || die 'PR model test failed'
# Soak loop (--soak) against the model for one second, fixed seed.
"$out/goblindma-tool" --soak-model 1 | grep -q '^GOBLINDMA_SOAK_PASS '

cc -std=c11 -O2 -Wall -Wextra -Werror "$REPO/tests/goblindma/review_probes/host-adversarial.c" "$src/goblindma_model.c" -o "$out/host-adversarial"
"$out/host-adversarial"
# TXQ VERSION 2 record directories: offline parse/self-check, including corrupt
# metadata, masks, truncated images and forbidden setup GO writes. No VFIO open.
# The TXQ test and its libaom-derived chain records ship with the AV1 research
# repository; set AV1_REPO to its checkout to run the test from here.
if [[ -n ${AV1_REPO:-} ]]; then
    python3 "$AV1_REPO/tests/test-txq-ddr-host.py" "$out/goblindma-tool"
else
    echo 'SKIP: TXQ record test (set AV1_REPO to the AV1 research checkout)'
fi
# Per-persona role clock, VERSION 5 and legacy base compatibility.
cc -std=c11 -O2 -Wall -Wextra -Werror -I"$src" "$REPO/tests/goblindma/role-clock-host.c" \
    "$src/goblindma.c" "$src/goblindma_model.c" -o "$out/role-clock-host"
"$out/role-clock-host" "$out/clock.MANIFEST"

#!/usr/bin/env bash
# Video DMA system test: root-port/HIP model + goblindma_top (edge, engine, register
# block) + behavioural DDR line port and BAR0 slave + host ring driver over MMIO.
# Then the same bench with the card's DDR chain in place of the behavioural
# line model (GOBLINDMA_TB_REAL_DDR: lease adapter, line fast path, memory
# service with page admission, runtime fault manager, EMIF model).
# Verilator only (the model uses associative arrays). goblindma_top is also
# linted, and elaborated by Icarus.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"
for tool in verilator iverilog; do need "$tool"; done
sim_jobs=${SIM_JOBS:-8}
[[ "$sim_jobs" =~ ^[0-9]+$ ]] && ((sim_jobs >= 1 && sim_jobs <= 16)) || die 'SIM_JOBS must be 1..16'
out=$(build_dir goblindma-engine)
rtl=("$REPO"/hardware/goblindma/rtl/*.sv "$REPO/hardware/platform/rtl/async_fifo.sv"
     "$REPO/hardware/platform/rtl/word_mirror_cdc.sv" "$REPO/hardware/platform/rtl/sync_fifo.sv")
bench=("$REPO/tests/goblindma/goblindma_engine_tb.sv" "$REPO/tests/goblindma/goblindma_hip_bfm.sv")
verilator --lint-only -Wall -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-PINCONNECTEMPTY \
    --top-module goblindma_top "${rtl[@]}" > "$out/lint.log" 2>&1 || { cat "$out/lint.log"; die "goblindma_top lint failed"; }
iverilog -g2012 -s goblindma_top -o "$out/icarus-elab" "${rtl[@]}" > "$out/icarus-elab.log" 2>&1 \
    || { cat "$out/icarus-elab.log"; die "goblindma_top Icarus elaboration failed"; }
# With the BFM's default completion space (195 CplH, 773 CplD) both limits
# bind at about the same point; the last two configurations shrink one of
# them so CplH alone, then CplD alone, limits admission (F3).
for cfg in "256 64 512 195 773" "128 128 256 195 773" "512 64 512 195 773" "256 64 512 24 773" "256 64 512 195 200"; do
    read -r mps rcb mrrs cplh cpld <<<"$cfg"
    tag="mps${mps}-rcb${rcb}-mrrs${mrrs}-cplh${cplh}-cpld${cpld}"
    verilator --binary -j "$sim_jobs" --timing -Wno-fatal --top-module goblindma_engine_tb \
        -GMPS="$mps" -GRCB="$rcb" -GMRRS="$mrrs" -GKO_CPLH="$cplh" -GKO_CPLD="$cpld" --Mdir "$out/obj-$tag" -o goblindma-engine-test \
        "${bench[@]}" "${rtl[@]}" > "$out/verilator-build-$tag.log" 2>&1 || {
        cat "$out/verilator-build-$tag.log"; die "goblindma_engine Verilator build failed ($tag)";
    }
    "$out/obj-$tag/goblindma-engine-test" +verilator+seed+${GOBLINDMA_SEED:-7} | tee "$out/verilator-$tag.log" | grep -E 'ERROR|PASS|phase ok|fatal' | head -40 || true
    grep -q "^GOBLINDMA_ENGINE_PASS mps=$mps rcb=$rcb mrrs=$mrrs cplh=$cplh cpld=$cpld " "$out/verilator-$tag.log" || die "goblindma_engine test failed ($tag)"
done
# 2.5 line-port batching: the whole bench again with batching on (resets,
# faults, quarantine, link reset), at the default 4/8 and at the extremes
# 1/0 (switch at every chance) and 128/255.
for pol in "4 8" "1 0" "128 255"; do
    read -r bl il <<<"$pol"
    tag=mps256-rcb64-mrrs512-cplh195-cpld773
    "$out/obj-$tag/goblindma-engine-test" +POLICY=1 +BATCH="$bl" +IDLE="$il" +verilator+seed+${GOBLINDMA_SEED:-7} \
        > "$out/verilator-$tag-batch$bl-idle$il.log" 2>&1 || true
    grep -q "^GOBLINDMA_ENGINE_PASS mps=256 " "$out/verilator-$tag-batch$bl-idle$il.log" \
        || { grep -E 'ERROR|fatal' "$out/verilator-$tag-batch$bl-idle$il.log" | head -20; die "goblindma_engine test failed with batching $bl/$il"; }
    echo "GOBLINDMA_ENGINE_BATCH_PASS batch=$bl idle=$il ddr=model"
done
# Phase C descriptor prefetch: the whole bench again with prefetch on both
# channels, on one, and together with batching at the library default 4/8;
# then on both channels with CplH alone and CplD alone limiting admission
# (a fetch then a data read back to back on one channel).
for run in "3 0 773" "1 0 773" "2 0 773" "3 1 773" "3 0 773 24" "3 0 200"; do
    read -r pf pol cpld cplh <<<"$run"
    tag=mps256-rcb64-mrrs512-cplh${cplh:-195}-cpld$cpld
    "$out/obj-$tag/goblindma-engine-test" +PREFETCH="$pf" +POLICY="$pol" +verilator+seed+${GOBLINDMA_SEED:-7} \
        > "$out/verilator-$tag-prefetch$pf-pol$pol.log" 2>&1 || true
    grep -q "^GOBLINDMA_ENGINE_PASS mps=256 " "$out/verilator-$tag-prefetch$pf-pol$pol.log" \
        || { grep -E 'ERROR|fatal' "$out/verilator-$tag-prefetch$pf-pol$pol.log" | head -20; die "goblindma_engine test failed with prefetch $pf policy $pol ($tag)"; }
    echo "GOBLINDMA_ENGINE_PREFETCH_PASS prefetch=$pf batch=$pol $tag ddr=model"
done
# Throughput guard (+perf): no backpressure, fixed host latency, one 256 KiB
# descriptor per direction at this host's MPS 128 / MRRS 512. Floors sit below
# the 2026-11-14 results (H2C 15.4, C2H 17.6 bytes per 200 MHz cycle) and
# above the limits found on the card before the fix (13.0 and 15.9).
verilator --binary -j "$sim_jobs" --timing -Wno-fatal --top-module goblindma_engine_tb \
    -GMPS=128 -GRCB=64 -GMRRS=512 -GKO_CPLH=195 -GKO_CPLD=773 --Mdir "$out/obj-perf" -o goblindma-engine-perf \
    "${bench[@]}" "${rtl[@]}" > "$out/verilator-build-perf.log" 2>&1 || {
    cat "$out/verilator-build-perf.log"; die "goblindma_engine perf build failed";
}
"$out/obj-perf/goblindma-engine-perf" +perf +verilator+seed+${GOBLINDMA_SEED:-7} > "$out/verilator-perf.log" 2>&1
grep -q '^GOBLINDMA_ENGINE_PERF_DONE' "$out/verilator-perf.log" || { cat "$out/verilator-perf.log"; die "goblindma_engine perf run failed"; }
"$out/obj-perf/goblindma-engine-perf" +perf +PREFETCH=3 +verilator+seed+${GOBLINDMA_SEED:-7} > "$out/verilator-perf-prefetch.log" 2>&1
grep -q '^GOBLINDMA_ENGINE_PERF_DONE' "$out/verilator-perf-prefetch.log" || { cat "$out/verilator-perf-prefetch.log"; die "goblindma_engine prefetch perf run failed"; }
! grep -q 'staging overflow' "$out/verilator-perf-prefetch.log" || die "goblindma_engine prefetch perf: staging overflow"
sed 's/^GOBLINDMA_ENGINE_PERF /GOBLINDMA_ENGINE_PERF_PREFETCH /' "$out/verilator-perf-prefetch.log" | grep '^GOBLINDMA_ENGINE_PERF_PREFETCH '
awk '/desc=262144x1/ { split($6, b, "="); dir = $2; floor = (dir == "h2c") ? 14.5 : 17.0;
       if (b[2] + 0 < floor) { printf "FAIL: prefetch %s %s bytes/cycle < %.1f\n", dir, b[2], floor; bad = 1 } n++ }
     END { exit (bad || n != 4) }' "$out/verilator-perf-prefetch.log" || die "goblindma_engine prefetch throughput below floor"
# Phase C at 4 KiB: prefetch and the H2C issue/release overlap keep small
# descriptors near the large-descriptor rate (2026-11-19 sim: H2C 15.3/14.9,
# C2H 17.0/16.8 bytes per cycle at host latency 40/300; before Phase C H2C
# was 7.7/4.3 and C2H 13.8/8.1).
awk '/desc=4096x64/ { split($6, b, "="); dir = $2; floor = (dir == "h2c") ? 14.0 : 16.0;
       if (b[2] + 0 < floor) { printf "FAIL: prefetch 4 KiB %s %s bytes/cycle < %.1f\n", dir, b[2], floor; bad = 1 } n++ }
     END { exit (bad || n != 4) }' "$out/verilator-perf-prefetch.log" || die "goblindma_engine 4 KiB throughput with prefetch below floor"
! grep -q 'staging overflow' "$out/verilator-perf.log" || die "goblindma_engine perf: staging overflow"
grep 'desc=262144x1' "$out/verilator-perf.log"
awk '/desc=262144x1/ { split($6, b, "="); dir = $2; floor = (dir == "h2c") ? 14.5 : 17.0;
       if (b[2] + 0 < floor) { printf "FAIL: %s %s bytes/cycle < %.1f\n", dir, b[2], floor; bad = 1 } n++ }
     END { exit (bad || n != 4) }' "$out/verilator-perf.log" || die "goblindma_engine throughput below floor"
# System level: the card's DDR chain behind the line port. Two configurations
# (MPS 256 and this host's MPS 128 / RCB 128), then the throughput guard.
ddr_rtl=("$REPO"/hardware/ddr3_bringup/rtl/{ddr_line_fast_path,ddr_emif_command_stage,ddr_multi_client_memory_service,ddr_runtime_fault_manager,ddr_application_client_mux,ddr_application_memory_service,ddr_page_allocator,ddr_page_access_guard,ddr_bad_page_map}.sv)
real_defs=(-DGOBLINDMA_TB_REAL_DDR -DCATAPULT_PAGE_ADMISSION -DCATAPULT_DDR_LINE_FABRIC)
for cfg in "256 64 512 195 773" "128 128 256 195 773"; do
    read -r mps rcb mrrs cplh cpld <<<"$cfg"
    tag="real-mps${mps}-rcb${rcb}-mrrs${mrrs}"
    verilator --binary -j "$sim_jobs" --timing -Wno-fatal "${real_defs[@]}" --top-module goblindma_engine_tb \
        -GMPS="$mps" -GRCB="$rcb" -GMRRS="$mrrs" -GKO_CPLH="$cplh" -GKO_CPLD="$cpld" --Mdir "$out/obj-$tag" -o goblindma-engine-test \
        "${bench[@]}" "${rtl[@]}" "${ddr_rtl[@]}" > "$out/verilator-build-$tag.log" 2>&1 || {
        cat "$out/verilator-build-$tag.log"; die "goblindma_engine real-DDR Verilator build failed ($tag)";
    }
    "$out/obj-$tag/goblindma-engine-test" +verilator+seed+${GOBLINDMA_SEED:-7} | tee "$out/verilator-$tag.log" | grep -E 'ERROR|PASS|phase ok|fatal|ready' | head -40 || true
    grep -q "^GOBLINDMA_ENGINE_PASS mps=$mps rcb=$rcb mrrs=$mrrs cplh=$cplh cpld=$cpld .* ddr=real " "$out/verilator-$tag.log" \
        || die "goblindma_engine real-DDR test failed ($tag)"
done
tag=real-mps128-rcb128-mrrs256
"$out/obj-$tag/goblindma-engine-test" +PREFETCH=3 +POLICY=1 +verilator+seed+${GOBLINDMA_SEED:-7} \
    > "$out/verilator-$tag-prefetch3-pol1.log" 2>&1 || true
grep -q "^GOBLINDMA_ENGINE_PASS mps=128 .* ddr=real " "$out/verilator-$tag-prefetch3-pol1.log" \
    || { grep -E 'ERROR|fatal' "$out/verilator-$tag-prefetch3-pol1.log" | head -20; die "goblindma_engine real-DDR test failed with prefetch"; }
echo "GOBLINDMA_ENGINE_PREFETCH_PASS prefetch=3 batch=1 ddr=real"
for pol in "4 8" "16 2"; do
    read -r bl il <<<"$pol"
    tag=real-mps128-rcb128-mrrs256
    "$out/obj-$tag/goblindma-engine-test" +POLICY=1 +BATCH="$bl" +IDLE="$il" +verilator+seed+${GOBLINDMA_SEED:-7} \
        > "$out/verilator-$tag-batch$bl-idle$il.log" 2>&1 || true
    grep -q "^GOBLINDMA_ENGINE_PASS mps=128 .* ddr=real " "$out/verilator-$tag-batch$bl-idle$il.log" \
        || { grep -E 'ERROR|fatal' "$out/verilator-$tag-batch$bl-idle$il.log" | head -20; die "goblindma_engine real-DDR test failed with batching $bl/$il"; }
    echo "GOBLINDMA_ENGINE_BATCH_PASS batch=$bl idle=$il ddr=real"
done
verilator --binary -j "$sim_jobs" --timing -Wno-fatal "${real_defs[@]}" --top-module goblindma_engine_tb \
    -GMPS=128 -GRCB=64 -GMRRS=512 -GKO_CPLH=195 -GKO_CPLD=773 --Mdir "$out/obj-real-perf" -o goblindma-engine-perf \
    "${bench[@]}" "${rtl[@]}" "${ddr_rtl[@]}" > "$out/verilator-build-real-perf.log" 2>&1 || {
    cat "$out/verilator-build-real-perf.log"; die "goblindma_engine real-DDR perf build failed";
}
"$out/obj-real-perf/goblindma-engine-perf" +perf +verilator+seed+${GOBLINDMA_SEED:-7} > "$out/verilator-real-perf.log" 2>&1
grep -q '^GOBLINDMA_ENGINE_PERF_DONE' "$out/verilator-real-perf.log" || { cat "$out/verilator-real-perf.log"; die "goblindma_engine real-DDR perf run failed"; }
sed 's/^GOBLINDMA_ENGINE_PERF /GOBLINDMA_ENGINE_PERF_REAL_DDR /' "$out/verilator-real-perf.log" | grep 'desc=262144x1'
awk '/desc=262144x1/ { split($6, b, "="); dir = $2; floor = (dir == "h2c") ? 14.5 : 17.0;
       if (b[2] + 0 < floor) { printf "FAIL: real DDR %s %s bytes/cycle < %.1f\n", dir, b[2], floor; bad = 1 } n++ }
     END { exit (bad || n != 4) }' "$out/verilator-real-perf.log" || die "goblindma_engine real-DDR throughput below floor"
printf 'Evidence: %s\n' "$out"

# Simultaneous real channel data movers plus the mixed role lane; all payload
# bytes use the existing host/DDR scoreboards. Role flush runs during DMA.
tag=mps256-rcb64-mrrs512-cplh195-cpld773
"$out/obj-$tag/goblindma-engine-test" +three_clients +short +POLICY=1 > "$out/three-clients.log" 2>&1
grep '^GOBLINDMA_THREE_CLIENTS_PASS ' "$out/three-clients.log" || { cat "$out/three-clients.log"; die 'three-client engine integration failed'; }
# Prepared addresses must follow a coalesced configuration/enable update.
bash "$REPO/scripts/test-gdma3-fetch-prep.sh"

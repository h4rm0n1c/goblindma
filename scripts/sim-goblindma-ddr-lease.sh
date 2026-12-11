#!/usr/bin/env bash
# goblindma DDR lease adapter (docs/GOBLINDMA_PLATFORM.md) against the real page
# authority and DDR line fast path, Icarus and Verilator. Host-only; never
# touches hardware.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"
need iverilog; need vvp; need verilator
out=$(build_dir goblindma-ddr-lease)
src=("$REPO/hardware/platform/rtl/sync_fifo.sv"
     "$REPO/hardware/ddr3_bringup/rtl/ddr_line_fast_path.sv"
     "$REPO/hardware/ddr3_bringup/rtl/ddr_emif_command_stage.sv"
     "$REPO/hardware/ddr3_bringup/rtl/ddr_multi_client_memory_service.sv"
     "$REPO/hardware/ddr3_bringup/rtl/ddr_runtime_fault_manager.sv"
     "$REPO/hardware/ddr3_bringup/rtl/ddr_application_client_mux.sv"
     "$REPO/hardware/ddr3_bringup/rtl/ddr_application_memory_service.sv"
     "$REPO/hardware/ddr3_bringup/rtl/ddr_page_allocator.sv"
     "$REPO/hardware/ddr3_bringup/rtl/ddr_page_access_guard.sv"
     "$REPO/hardware/ddr3_bringup/rtl/ddr_bad_page_map.sv"
     "$REPO/hardware/goblindma/rtl/goblindma_ddr_lease.sv"
     "$REPO/tests/goblindma/goblindma_ddr_lease_tb.sv")
defines=(-I"$REPO/tests/goblindma" -DCATAPULT_PAGE_ADMISSION -DCATAPULT_DDR_LINE_FABRIC)
verilator --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDPARAM "$REPO/hardware/goblindma/rtl/goblindma_ddr_lease.sv" \
    "$REPO/hardware/platform/rtl/sync_fifo.sv" --top-module goblindma_ddr_lease
iverilog -g2012 "${defines[@]}" -s goblindma_ddr_lease_tb -o "$out/lease" "${src[@]}"
vvp -n "$out/lease" | tee "$out/lease-icarus.log"
verilator --binary -j "${SIM_JOBS:-8}" --timing -Wno-fatal "${defines[@]}" --top-module goblindma_ddr_lease_tb \
    --Mdir "$out/lease-obj" -o sim "${src[@]}" >"$out/lease-verilator-build.log" 2>&1 \
    || { cat "$out/lease-verilator-build.log"; die "Verilator build failed"; }
"$out/lease-obj/sim" | tee "$out/lease-verilator.log"
for log in "$out/lease-icarus.log" "$out/lease-verilator.log"; do
    grep -q '^GOBLINDMA_DDR_LEASE_PASS' "$log" || die "goblindma_ddr_lease_tb did not pass in $(basename "$log")"
done
printf 'PASS: goblindma DDR lease adapter with the real page authority, Icarus and Verilator\nEvidence: %s\n' "$out"

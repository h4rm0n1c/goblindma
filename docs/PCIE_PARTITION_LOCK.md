# Locked PCIe DMA placement (design partitions)

Status (2026-11-13): **the whole-system lock works.** The `system` scope,
reused in-project (`reuse` mode), passed timing at two new seeds with the
preserved PCIe system. The narrow `dma` scope failed. Importing the `system`
scope from a qxp file also failed.

## Clock split + lock (2026-11-14): stopped

Define builds of the `system` scope with `CATAPULT_CONTROL_CLOCK_SPLIT=1`:

| Build | Seed | Setup (ns) | Worst paths |
| --- | --- | --- | --- |
| `W0B6O2` | 2 | −3.183 | our `admission_bypass_hit` CDC compare was unconstrained (fixed in the build script); then 100 Intel DMA paths to −0.79 |
| `b7IAoz` | 5 | −0.176 | not extracted |

No define pass, so no split lock. The interim image remains the 2026-11-13
reuse builds below. Effort moved to [our own DMA](GOBLINDMA_SPEC.md).

## Result of the `system` scope (2026-11-13)

| Build | Mode | Seed | Setup / hold (ns) | SOF |
| --- | --- | --- | --- | --- |
| `5rBsSc` | define | 5 | +0.038 / +0.032 (PASS; exported to `build/pcie-partitions-5rBsSc`) | `7ddd6891…` |
| `kicmjz` | define | 2 | −0.262 | — |
| `2PHiS1` | import | 3 | synthesis error | — |
| `ywHCuk` | import | 7 | synthesis error | — |
| `mC6Yl4` | reuse from `5rBsSc` | 3 | +0.051 / +0.032 (PASS) | `0e9e3e28…` |
| `gHkMMS` | reuse from `5rBsSc` | 7 | +0.081 / +0.032 (PASS) | `114dd988…` |

- Both reuse builds preserved placement for 76,599 of 123,761 nodes (61.89%)
  and routing for 61,474 nets: 100% of what was requested. The PCIe system
  partition is all of that (CONFIRMED, fit report "Incremental Compilation
  Preservation Summary"). Both also pass the line-fabric CDC check.
- A qxp import of `pcie_system` fails in elaboration. `sld_hub` computes an IR
  width of −1, because the Nios II debug JTAG node inside `alt_xcvr_reconfig`
  is hidden in the imported netlist. Hence the `reuse` mode.
- These are the first seeds where the Gen3 DMA image passed timing other than
  seed 5. Without the lock, seeds 2, 3 and 7 failed by −0.1 to −0.8 ns. Two
  seeds is only a small sample, so it is not yet proven for every seed.
- No reuse SOF has been loaded onto the card.

## `reuse` mode

`CATAPULT_PCIE_PARTITION=reuse CATAPULT_PCIE_PARTITION_FROM=build/catapult-diag.XXXX`
builds a new project with the same partition assignments, then:

- refuses a source that did not use `define` or failed its verdict
  (`scripts/partition-source-verdict.py`, result in
  `pcie-partition-reuse.verdict.json`);
- copies the source's `db/` and `incremental_db/`;
- compiles `pcie_system` at `POST_FIT` with `PLACEMENT_AND_ROUTING`
  preservation and `PARTITION_IGNORE_SOURCE_FILE_CHANGES ON`;
- writes `pcie-partition-reuse.MANIFEST` (source build and seed).

A reuse build's provenance is the pair (this build, its source build). Any
change to RTL inside `pcie_system` (gate, aperture, platform control, Qsys)
is **ignored** by a reuse build. That change needs a new define build and
seed sweep first.

## Result of the narrow scope (2026-11-13)

| Build | Mode | Seed | Setup / hold (ns) |
| --- | --- | --- | --- |
| `RyS3hB` | define, `dma` | 5 | +0.045 / +0.035 (PASS; exported to `build/pcie-partitions-RyS3hB`) |
| `2hK9Es` | define, `dma` | 2 | −0.106 / +0.015 |
| `dUESxA` | import, `dma` | 3 | −0.723 / −0.025 |
| `bE23fH` | import, `dma` | 7 | −0.721 / +0.015 |

- Preservation worked: the fitter kept placement for 54,718 nodes and
  routing for 34,544 nets, 100% of the requested amount (CONFIRMED,
  `bE23fH` fit report).
- The failures are boundary round trips. The worst path, read mover
  `avmmwr_state` → `rxm_cmd_fifo`, starts and ends in the locked read mover
  but passes through the freely placed interconnect and our burst port
  (`waitrequest`/`write`).
- Our own `platform_ddr_usable_pages → platform_events` paths also degraded
  (about −0.61 ns), once the locked IP held the area next to the HIP.
- A partition boundary that combinational logic crosses in both directions
  cannot be locked usefully. Hence the `system` scope.

Scopes (`CATAPULT_PCIE_PARTITION_SCOPE`):

- `system` (default): one partition, `pcie_system` =
  `pcie1_inventory_top:pcie_status|pcie_x1:ep_pcie1`. It holds the HIP,
  transceivers, both reconfiguration controllers, Intel DMA, the
  interconnects, our gate and aperture, and platform control. Changes to the
  gate or aperture need a new define/export.
- `dma`: the two narrow partitions below. Kept for reference only.

## Why

The Gen3 DMA image's setup failures sit almost entirely inside Intel's soft
AVMM DMA at 250 MHz. Seed 5 of the Phase A build (2026-11-13, worst −0.166 ns)
had 197 of its 200 worst paths there:

| Paths | From → to |
| --- | --- |
| 101 | TX FIFO counters (`altpcie_fifo`) |
| 45 | write mover data alignment |
| 41 | read mover → FIFO |

The device is 20% full and the speed grade is C1. The same RTL ranges from
+0.026 to −0.814 ns with the placement seed alone, so any change elsewhere
moves these paths. This is CONFIRMED in the seed 2, 3, 5 and 7 reports.

## What is locked

| Partition | Hierarchy under `pcie1_inventory_top:pcie_status|pcie_x1:ep_pcie1` |
| --- | --- |
| `pcie_dma_app` | `altpcie_256_hip_avmm_hwtcl:dut|altpcieav_256_app:altpcieav_256_app` (read/write data movers, TX slave, RX master, TX FIFO) |
| `pcie_dma_ctrl` | `dma_control:dma_control_0` (descriptor controller) |

Some parts stay in `Top` and are re-placed freely:

- the hard PCIe block and transceivers;
- `alt_xcvr_reconfig_0` and `pcie_reconfig_driver_0`. Quartus requires
  transceivers, their reconfiguration logic and their reference clocks to
  share one partition (messages 178014 and 16718);
- the interconnects;
- our gate and aperture, and everything else.

## Flow

1. **Define and build.** Declare the partitions and build:
   `CATAPULT_PCIE_PARTITION=define CATAPULT_PCIE_GEN=3 CATAPULT_DDR_DMA_TARGET=1 bash scripts/build-catapult-diag.sh`.
   Seed-sweep until the verdict passes. The partition boundaries themselves stop
   cross-boundary optimisation.
2. **Export.** Run `scripts/export-pcie-partitions.sh BUILD_DIR OUT_DIR`.
   - It refuses a build that failed the `catapult-status` verdict, an import
     build, and an existing output directory.
   - It writes post-fit `.qxp` files with routing, plus a `MANIFEST` that
     records the source build, SOF hash, seed and qxp hashes.
3. **Import.** Later builds set `CATAPULT_PCIE_PARTITION=import
   CATAPULT_PCIE_PARTITION_DIR=OUT_DIR`. The build then:
   - runs elaboration;
   - runs `quartus_cdb --incremental_compilation_import`;
   - compiles with both partitions at `POST_FIT` and
     `PLACEMENT_AND_ROUTING` preservation.

   The import `MANIFEST` and qxp hashes are copied into the build directory as
   provenance.

The partitions are supported only in the single-flow compile: no native or
packet QSFP mode, and no temperature service.

## Rules

- The `.qxp` files contain Intel-generated netlists. Keep them in `build/` or
  the checkpoint store, never in `catapult-v2-reference`.
- An imported build carries the exporting build's netlist for those two
  partitions. Its provenance is the pair (this build, the import MANIFEST).
- Re-export when the Qsys parameters of the DMA IP change, e.g. the
  data-mover address width or the descriptor table size. An import does not
  pick up IP changes.

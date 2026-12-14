# Validation

This page is the validation matrix for this repository.
It separates card measurements, simulations, builds, analysis and proposals.
Evidence labels follow the rules in the reference manual, chapter 00.

> Card results used platform images with six PCIe transceiver settings and a Gen3 equalisation table decoded from the factory image; the board reference publishes them. The platform image builder is not published. See LIMITATIONS.md.

## Release checks

These checks ran on 2026-12-12 from the release tree, not from the development tree.
They used no card. Build checks used the unmodified Quartus installation.

| Check | Command | Result | Tool state | Notes |
| --- | --- | --- | --- | --- |
| docs-check | `make docs-check` | PASS | Python 3.13 | 0 s |
| test | `make test` | PASS | Python 3.13 | No Python tests in this repository; target is empty |
| sim-goblindma-ddr-lease | `make sim-goblindma-ddr-lease` | PASS | Icarus Verilog 12.0, Verilator 5.032, GCC 14.2 | 27 s |
| sim-goblindma-edge | `make sim-goblindma-edge` | PASS | Icarus Verilog 12.0, Verilator 5.032, GCC 14.2 | 25 s |
| sim-goblindma-engine | `make sim-goblindma-engine` | PASS | Icarus Verilog 12.0, Verilator 5.032, GCC 14.2 | 1596 s |
| sim-goblindma-hip-bfm | `make sim-goblindma-hip-bfm` | PASS | Icarus Verilog 12.0, Verilator 5.032, GCC 14.2 | 27 s |
| sim-goblindma-three-clients | `make sim-goblindma-three-clients` | PASS | Icarus Verilog 12.0, Verilator 5.032, GCC 14.2 | 36 s |
| test-gdma3-fetch-prep | `make test-gdma3-fetch-prep` | PASS | Icarus Verilog 12.0, Verilator 5.032, GCC 14.2 | 4 s |
| test-gdma3-order-events | `make test-gdma3-order-events` | PASS | Icarus Verilog 12.0, Verilator 5.032, GCC 14.2 | 1 s |
| test-gdma3-seq-reset | `make test-gdma3-seq-reset` | PASS | Icarus Verilog 12.0, Verilator 5.032, GCC 14.2 | 0 s |
| test-gdma3-timeout-race | `make test-gdma3-timeout-race` | PASS | Icarus Verilog 12.0, Verilator 5.032, GCC 14.2 | 0 s |
| test-libgoblindma | `make test-libgoblindma` | PASS | Icarus Verilog 12.0, Verilator 5.032, GCC 14.2 | 7 s; TXQ record test reports SKIP without AV1_REPO (encoder research repository) |
| edge-fit | `GOBLINDMA_FIT_SEEDS="1 2 3" make edge-fit` | PASS | Quartus Prime Standard 25.1std.0 Build 1129, unmodified (fitter library SHA-256 eec1cd26…) | Stand-alone edge fit, three fits, all corners positive; worst setup +0.752 ns, hold +0.036 ns, recovery +1.424 ns, removal +0.081 ns; 631 s |

## Claim summary

| Class | Meaning | Claims |
| --- | --- | --- |
| Hardware-demonstrated | Measured on our X930613-001 card. One card, one host. | 7 |
| Simulation-demonstrated | Host simulation only. Not a card measurement. | 0 |
| Build-verified | Compile, fit or timing result. Not a card measurement. | 2 |
| Offline analysis | Analysis of saved data, models or source. Not a new card measurement. | 0 |
| External source | Vendor, manufacturer or community source. Not our measurement. | 0 |
| Proposed, inferred or open | Not demonstrated. The statement gives the open question or the proposal. | 2 |

## Hardware-demonstrated

Measured on our X930613-001 card. One card, one host.

| Claim | Label | Context | Statement | Sources |
| --- | --- | --- | --- | --- |
| `goblindma-throughput` | CONFIRMED | card-trial | GoblinDMA moved 16 MiB at 2,850 MB/s host to card and 3,496 MB/s card to host with 16 MiB descriptors, data compared, one direction at a time. | [evidence/2026-11-16-goblindma/findings.json](evidence/2026-11-16-goblindma/findings.json) |
| `goblindma-small-descriptors` | CONFIRMED | card-trial | With 4 KiB descriptors GoblinDMA moved 1,222 MB/s host to card and 1,956 MB/s card to host. | [evidence/2026-11-16-goblindma/findings.json](evidence/2026-11-16-goblindma/findings.json) |
| `goblindma-duplex-slowdown` | CONFIRMED | card-trial | With both directions at once, each direction fell to 742-1,097 MB/s; all 12 runs were data-correct. | [evidence/2026-11-16-goblindma/findings.json](evidence/2026-11-16-goblindma/findings.json) |
| `goblindma-reset-trial` | CONFIRMED | card-trial | After the card-to-host drain fix, 60 rounds of channel and engine resets under load accounted for all 7,560 descriptors with no faults on three images. | [evidence/2026-11-16-goblindma/findings.json](evidence/2026-11-16-goblindma/findings.json) |
| `goblindma-drain-defect` | CONFIRMED | card-trial-and-simulation | Before the fix, a drain that ignored an offered DDR read caused a channel DDR watchdog fault during reset trials; engine bench phase 8i reproduces it. | [evidence/2026-11-16-goblindma/findings.json](evidence/2026-11-16-goblindma/findings.json) |
| `goblindma-ecc-over-pcie` | CONFIRMED | card-trial | DDR ECC controller registers read through GoblinDMA BAR2 match the JTAG reading of 2026-10-13. | [evidence/2026-11-16-goblindma/findings.json](evidence/2026-11-16-goblindma/findings.json) |
| `goblindma-duplex-alternation` | CONFIRMED | source-and-saved-card-logs | GoblinDMA v1.5 alternates DDR direction after every 64-byte line when both channels are busy; on the card, duplex reaches only 1.0-1.1 GB/s each way with 1 MiB descriptors. | [evidence/2026-11-18-goblindma-plan/findings.json](evidence/2026-11-18-goblindma-plan/findings.json) |

## Build-verified

Compile, fit or timing result. Not a card measurement.

| Claim | Label | Context | Statement | Sources |
| --- | --- | --- | --- | --- |
| `intel-avmm-dma-gen3-timing` | CONFIRMED | build-reports | Gen3 builds failed timing inside Intel's AVMM DMA at 250 MHz; the GoblinDMA image met timing with setup +0.275 ns. | [evidence/2026-11-16-goblindma/findings.json](evidence/2026-11-16-goblindma/findings.json) |
| `platform-footprint-0CzORQ` | CONFIRMED | fit-report | The GoblinDMA platform image 0CzORQ uses 19,566 of 172,600 ALMs, 326 of 2,014 RAM blocks and no DSP blocks. | [evidence/2026-11-16-goblindma/findings.json](evidence/2026-11-16-goblindma/findings.json) |

## Proposed, inferred or open

Not demonstrated. The statement gives the open question or the proposal.

| Claim | Label | Context | Statement | Sources |
| --- | --- | --- | --- | --- |
| `goblindma-duplex-cause` | INFERRED | card-counters-and-design | The duplex slowdown comes from DRAM read/write turnaround, because the line arbiter alternates direction on every DDR line. | [evidence/2026-11-16-goblindma/findings.json](evidence/2026-11-16-goblindma/findings.json) |
| `goblindma-plan-v15-25` | CONFIRMED | design-decision | GoblinDMA v2 is superseded with no RTL written; the plan is to finish v1.5 and then add 2.5 direction batching and a shared DDR scheduler. | [evidence/2026-11-18-goblindma-plan/findings.json](evidence/2026-11-18-goblindma-plan/findings.json) |

# GoblinDMA

GoblinDMA is a PCIe DMA engine for the Intel Stratix V hard IP with its 256-bit Avalon-ST interface.
It moves data between host memory and card DDR3 through submission and completion rings in host memory.
`libgoblindma` and `goblindma-tool` drive it from Linux user space through VFIO.

The engine was written for the Microsoft X930613-001 card (Catapult v2).
It replaced Intel's Avalon-MM DMA on that card.
The project is not affiliated with Microsoft or Intel.

> **Experimental release.** GoblinDMA is research engineering, published as is.
> It is not a qualified product. The integration into a buildable card image is not part of this repository.
> No card image built from this repository has run on hardware.

## Status

### Validated with this repository alone

| Capability | Status | Evidence |
| --- | --- | --- |
| Engine, edge, DDR lease and line arbiter logic | Simulation-demonstrated | `make sim` |
| GoblinDMA 3 changes: fetch preparation, ordering, timeout race, sequence reset | Simulation only | `make sim` |
| `libgoblindma` and `goblindma-tool` against the cycle model | Host tests pass | `make test-libgoblindma` |
| Stand-alone edge fit, unmodified Quartus 25.1std, three fits: worst setup +0.752 ns, hold +0.036 ns | Build-verified, 2026-12-12 | `make edge-fit`, [VALIDATION.md](VALIDATION.md) |

### Card results from platform images built outside this repository

These ran on one card in one host, in Gen3 x8 platform images from a private image builder.
The images used six PCIe transceiver settings and a Gen3 equalisation table decoded from the card's factory image.
The [board reference](https://github.com/h4rm0n1c/x930613-board-reference) publishes those settings, but not the image builder, so you cannot rebuild these images from this release.

| Capability | Status | Evidence |
| --- | --- | --- |
| Gen3 x8 DMA, one direction at a time, version 1.5: 2,850 MB/s host to card, 3,496 MB/s card to host | Hardware-demonstrated, one card | Claim `goblindma-throughput` |
| Duplex with version 1.5: 742 to 1,097 MB/s each way, all data correct | Hardware-demonstrated | Claim `goblindma-duplex-slowdown` |
| Duplex with line batching (version 2.5 steps 1 and 2), 1 MiB: 2,291 to 2,348 / 2,313 to 2,375 MB/s | Hardware-demonstrated, image `1H2ej2` | [Control record](docs/GOBLINDMA_CTRL.md) |
| Descriptor prefetch (Phase C): 4 KiB host to card 2,830 to 2,836 MB/s | Hardware-demonstrated, image `6LxBKR` | [Plan record](docs/GOBLINDMA_PLAN.md) |
| Soak, both directions and the sequencer, 7,200 s, no errors | Hardware-demonstrated, image `XZQhSD` | [Plan record](docs/GOBLINDMA_PLAN.md) |
| Platform event MSI, one interrupt per event | Hardware-demonstrated, image `gTaqFC` | [Host record](docs/GOBLINDMA_HOST.md) |
| Channel and engine reset under load, 60 rounds, 7,560 descriptors accounted for | Hardware-demonstrated | Claim `goblindma-reset-trial` |
| DDR ECC registers read through BAR2 | Hardware-demonstrated | Claim `goblindma-ecc-over-pcie` |
| Gen3 platform image timing at 250 MHz: setup +0.275 ns | Build-verified | Claim `intel-avmm-dma-gen3-timing` |

### Not done

| Item | State |
| --- | --- |
| Card image built from public sources | Not available. The Gen3 starting system for the hard IP came from an unpublished builder |
| GoblinDMA on hardware with Quartus default transceiver settings | UNTESTED. The board reference's default-settings image trained only Gen2 x2 on the card ([board reference](https://github.com/h4rm0n1c/x930613-board-reference)) |
| Version 2.5 steps 3 and 4 throughput | Modelled at 4.1 to 4.7 GB/s each way in duplex with [the Python model](tools/goblindma_model/README.md); not measured (INFERRED) |

Every claim is in [VALIDATION.md](VALIDATION.md) with its context and sources.

## Start here

1. Run `make check`. It needs Icarus Verilog, Verilator, GCC and Python only.
2. Read [ARCHITECTURE.md](ARCHITECTURE.md) and the [specification](docs/GOBLINDMA_SPEC.md).
3. Read [BUILD.md](BUILD.md) before you plan a card image.

`make check` does not program hardware, load a driver or touch a PCIe device.

## Repository map

| Path | Content |
| --- | --- |
| `hardware/goblindma/rtl/` | Engine, edge, register block, tag tables, DDR lease and line arbiter |
| `hardware/goblindma/fit/`, `constraints/` | Stand-alone fit wrappers and constraints |
| `hardware/ddr3_bringup/rtl/`, `hardware/platform/rtl/` | Shared DDR service and clock-crossing primitives, copies from the board reference |
| `host/linux/libgoblindma/` | Library, cycle model and `goblindma-tool` |
| `tests/goblindma/` | Test benches and review probes |
| `docs/` | Specification, design records, reviews and lessons |
| `evidence/` | Dated card findings; images appear as SHA-256 values only |

## Related repositories

| Repository | Relation |
| --- | --- |
| [x930613-board-reference](https://github.com/h4rm0n1c/x930613-board-reference) | Board facts, platform services and safety rules |
| [x930613-pr-shell](https://github.com/h4rm0n1c/x930613-pr-shell) | Partial reconfiguration shell that keeps GoblinDMA running while a role image loads (experimental, simulation release) |
| [fpga-av1-encoder-research](https://github.com/h4rm0n1c/fpga-av1-encoder-research) | AV1 encoder research that uses GoblinDMA for frame transfer (experimental) |

## Documents

| Document | Purpose |
| --- | --- |
| [ARCHITECTURE.md](ARCHITECTURE.md) | Data path and control diagrams |
| [BUILD.md](BUILD.md) | Builds you can repeat and their limits |
| [DEPENDENCIES.md](DEPENDENCIES.md) | Toolchain manifest |
| [TESTING.md](TESTING.md) | Simulations, host tests and card procedures |
| [HARDWARE_REQUIREMENTS.md](HARDWARE_REQUIREMENTS.md) | Card, host and slot |
| [VALIDATION.md](VALIDATION.md) | Validation matrix |
| [LIMITATIONS.md](LIMITATIONS.md) | Known limitations |
| [PROVENANCE.md](PROVENANCE.md), [NOTICE.md](NOTICE.md), [LICENSE](LICENSE) | Origin, notices and licences |

## Licence

RTL uses CERN-OHL-P-2.0.
Software and scripts use BSD-2-Clause.
Documentation uses CC-BY-4.0.
`REUSE.toml` gives the licence of each file.
See [LICENSE](LICENSE) and [NOTICE.md](NOTICE.md).

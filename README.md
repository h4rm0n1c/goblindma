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

### Earlier card results that depend on withheld settings

These ran on one card, in platform images that used PCIe transceiver and equalisation settings derived from the factory image.
This release withholds those settings and the image builder, so you cannot reproduce these results from this repository.
Throughput and latency figures from those runs are omitted.

| Capability | Status | Evidence |
| --- | --- | --- |
| Data moved host to card and card to host, Gen3 x8, data compared | Functional on hardware, withheld settings | Claim `goblindma-throughput` (figures omitted) |
| Both directions at once, all data correct | Functional on hardware, withheld settings | Claim `goblindma-duplex-slowdown` (figures omitted) |
| Soak, both directions and the sequencer, 7,200 s, no errors | Functional on hardware, withheld settings | [Plan record](docs/GOBLINDMA_PLAN.md) |
| Platform event MSI, one interrupt per event | Functional on hardware, withheld settings | [Host record](docs/GOBLINDMA_HOST.md) |
| Channel and engine reset under load, 60 rounds, 7,560 descriptors accounted for | Functional on hardware, withheld settings | Claim `goblindma-reset-trial` |
| DDR ECC registers read through BAR2 | Functional on hardware, withheld settings | Claim `goblindma-ecc-over-pcie` |

### Not done

| Item | State |
| --- | --- |
| Card image built from public sources | Not available. The Gen3 starting system for the hard IP came from an unpublished builder |
| GoblinDMA on hardware with Quartus default transceiver settings | UNTESTED. The board reference's default-settings image trained only Gen2 x2 on the card ([board reference](https://github.com/h4rm0n1c/x930613-board-reference)) |
| Version 2.5 steps 3 and 4 | Proposed; model only (INFERRED) |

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

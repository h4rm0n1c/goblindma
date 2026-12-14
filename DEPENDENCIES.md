# Dependencies and toolchain

| Tool | Tested version | Needed by |
| --- | --- | --- |
| Bash | 5.2 | All scripts |
| GNU Make | 4.4.1 | `make` targets |
| Python | 3.13, standard library only | Generators, model, tests |
| GCC | 14.2 | Host library, Verilator models |
| Icarus Verilog | 12.0 | Simulations |
| Verilator | 5.032 | Simulations |
| Quartus Prime Standard | 25.1std.0 Build 1129, unmodified, with Stratix V support | `make edge-fit` only |
| Linux with VFIO and an IOMMU | Kernel 6.12 tested | Card use only |

`make check` needs no Quartus installation and no network access.

## Shared source

`hardware/ddr3_bringup/rtl/` and `hardware/platform/rtl/` are copies of files in the board reference repository.
The simulations need them.
Changes belong in the board reference first.

## Optional input

| Input | Variable | Use |
| --- | --- | --- |
| Checkout of [fpga-av1-encoder-research](https://github.com/h4rm0n1c/fpga-av1-encoder-research) | `AV1_REPO` | Runs the TXQ record test in `scripts/test-libgoblindma.sh`; without it the test reports SKIP |

This repository contains no Intel IP and no third-party source.

# Build

This page states what you can build from this repository.
No build target programs the card.

## What you can build

| Output | Command | Tools | State |
| --- | --- | --- | --- |
| Simulations and host library tests | `make check` | Icarus, Verilator, GCC, Python | Repeatable from this repository |
| `libgoblindma` and `goblindma-tool` | `make test-libgoblindma` | GCC | Repeatable; the test builds both |
| Stand-alone fit of the edge, core or complete engine | `make edge-fit` | Unmodified Quartus 25.1std | Repeatable; resource and timing review only |
| Card image with GoblinDMA, DDR and PCIe | Not available | Not applicable | Builder not published |

The card images in the records came from a private card-image builder.
That builder reads inputs that this project cannot publish.
[LIMITATIONS.md](LIMITATIONS.md) describes the gap.
The board reference repository records the platform services and the pins.

## Stand-alone fit

The stand-alone fit puts every engine port on a registered virtual pin.
It checks resource use and timing at 250, 200 and 125 MHz.
It does not run the assembler and makes no SOF.

```sh
export QUARTUS_ROOTDIR=/opt/intelFPGA/25.1std/quartus
GOBLINDMA_FIT_TOP=edge GOBLINDMA_FIT_SEEDS="1 2 3" make edge-fit
```

| Variable | Values | Effect |
| --- | --- | --- |
| `GOBLINDMA_FIT_TOP` | `edge`, `core`, `top` | Edge only; edge and engine; or edge, engine and registers |
| `GOBLINDMA_FIT_SEEDS` | Positive integers | One project for each fitter seed |

The script regenerates the wrapper with `scripts/gen-goblindma-fit-wrapper.py`.
`scripts/goblindma-edge-fit-report.tcl` writes the timing summary.

## Host library

```sh
cc -std=c11 -O2 -Wall -Wextra -Werror -o goblindma-tool \
  host/linux/libgoblindma/goblindma.c host/linux/libgoblindma/goblindma_model.c \
  host/linux/libgoblindma/goblindma-tool.c
```

The library uses VFIO and needs no kernel module of its own.
`scripts/test-libgoblindma.sh` shows the complete set of compiler flags and tests.

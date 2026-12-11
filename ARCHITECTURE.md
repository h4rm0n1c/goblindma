# Architecture

GoblinDMA has two channels: host to card (H2C) and card to host (C2H).
Each channel has a submission ring and a completion ring in host memory.
The host writes a doorbell register in BAR2 after it adds descriptors.
The [specification](docs/GOBLINDMA_SPEC.md) defines the rings, registers and error codes.

## Data path

```mermaid
flowchart LR
  subgraph Host
    SQ[Submission rings] --- LIB[libgoblindma over VFIO]
    CQ[Completion rings] --- LIB
    BUF[DMA buffers, IOMMU-mapped]
  end
  subgraph Card["Stratix V"]
    HIP["PCIe hard IP X0, Avalon-ST 256, 250 MHz"]
    EDGE["goblindma_edge: TLP build and parse, tag table, reorder RAM"]
    ENG["goblindma_engine: descriptor fetch, channels, completions"]
    CTRL["goblindma_ctrl: BAR2 registers, doorbells, MSI"]
    ARB["goblindma_line_arbiter and DDR lease"]
    DDR["DDR memory service: allocation, ownership, ECC, 64-byte lines"]
  end
  LIB -- "doorbell, BAR2" --> CTRL
  HIP --- EDGE --- ENG
  CTRL --- ENG
  ENG --- ARB --- DDR
  EDGE -- "memory reads and writes" --- BUF
  EDGE -- "descriptor fetch, completion write" --- SQ
  EDGE --- CQ
```

## Clock domains

| Domain | Frequency | Blocks |
| --- | --- | --- |
| Hard IP `coreclkout_hip` | 250 MHz (Gen3 x8) | Edge: packet parse and build, credits, tag table |
| DDR3 controller AFI clock | 200 MHz | Engine, line port, lease adapter, memory service |
| Board clock `ctrl_clk` | 125 MHz | Registers, error state, events, BAR0 master |

Clock crossings use the asynchronous FIFOs and word mirrors in `hardware/platform/rtl/`.
[TIMING_AUDIT.md](docs/TIMING_AUDIT.md) describes the post-fit crossing audit.

## Safety rules in the design

| Rule | Mechanism |
| --- | --- |
| Every outstanding read is accounted for | Tag table and reorder RAM; a channel can be proven idle |
| A channel reset does not reset the card | Per-channel drain and quarantine |
| Card memory access is checked | DDR lease and page ownership checks in the memory service |
| A dead endpoint stops all host access | `goblindma_dead()` in the library |
| Bus mastering is on only while the engine runs | `goblindma_start()` and `goblindma_stop()` |

## Design history

| Version | Content | State |
| --- | --- | --- |
| 1 | First card DMA, Gen3 x8 | Hardware-demonstrated |
| 1.5 | Lifecycle, reset hardening, C2H drain fix | Hardware-demonstrated |
| 2 | Redesign | Superseded; no RTL |
| 2.5 steps 1 and 2 | Counters and line-port batching | Hardware-demonstrated |
| Phase C | Descriptor prefetch, second descriptor input | Hardware-demonstrated |
| 2.5 steps 3 and 4 | Further duplex scheduling | Proposed; parked in version 3 |
| 3 | Fetch preparation, ordering, timeout race, sequence reset | Simulation only |

The design records in `docs/` keep the history, including reviews and rejected options.

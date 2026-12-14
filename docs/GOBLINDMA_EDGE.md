# GoblinDMA edge (250 MHz)

Status (2026-11-14): RTL passes simulation against the root-port/HIP model
and closes timing standalone at 250/200/125 MHz on three seeds (below). Not in
the platform image yet, never on the card. Spec: [GOBLINDMA_SPEC](GOBLINDMA_SPEC.md); microarchitecture:
[GOBLINDMA_REVIEW](GOBLINDMA_REVIEW.md) section 2.

## Files

| File | Role |
| --- | --- |
| `hardware/goblindma/rtl/goblindma_edge.sv` | top; every clock crossing of the DMA |
| `hardware/goblindma/rtl/goblindma_edge_rx.sv` | RX R0–R4: completion steering, request records |
| `hardware/goblindma/rtl/goblindma_edge_tx.sv` | TX former, arbiter, readyLatency 3, MSI |
| `hardware/goblindma/rtl/goblindma_edge_tagtab.sv` | 32 x 5 request rows (MLAB) and armed bits |
| `hardware/goblindma/rtl/goblindma_edge_cfg.sv` | `tl_cfg` sampler |
| `hardware/goblindma/rtl/goblindma_reorder_ram.sv` | 512 x 256 reorder RAM, write 250 / read 200 |
| `tests/goblindma/goblindma_edge_tb.sv` | edge + model + behavioural engine and control |
| `scripts/sim-goblindma-edge.sh` | `make goblindma-edge-sim`, in `make check` |

Crossings use the existing `async_fifo` (now with a read-side `rd_written`
count) and `word_mirror_cdc`.

## Changes from the review's section 2

- **Completion event at eop, not at the header.** The event is pushed in the
  same cycle as the packet's last row write. The engine can therefore read
  every row of an event as soon as the event has crossed; no wait rule. An
  `rx_st_err` on any beat still turns the event into an error.
- **Store and forward by counting, not by push order.** The TX former grants
  a posted packet only when the row FIFO's read-side written count, minus the
  rows it has already granted, covers the packet. Completion beats from the
  125 MHz side are counted the same way (`cp_nbeats` on the sop beat, a new
  port). The engine may push rows and header in either order. With separate
  FIFOs, push order alone does not guarantee that the rows are visible first:
  each pointer is synchronised separately.
- **`rq_addr` is 16 bits** (`RQ_ADDR_BITS`): the platform BAR0 map already
  uses offsets up to `0x6070`.
- **`rx_st_ready` margin 12**, not 8. Up to 9 beats can arrive after the
  decision: readyLatency 3, the ready register, the free-count register, and
  R0..R3.
- **v1 credit block** is a 72-bit `tx_cred_*` snapshot mirrored to 125 MHz.
  There is no gate (F5).
- **Simple TX timing:** one grant cycle plus a 3-cycle settle after each
  packet, so the registered heads and counts reflect the pops. A 256 B write
  takes 9 beats plus 4 idle. That is fine for C2H bitstream rates; overlapping
  the grant with the last beat is a later optimisation.

## Simulation

`scripts/sim-goblindma-edge.sh` runs MPS/RCB 256/64, 128/128 and 512/64. Each run
covers:

- 4000 random operations: H2C reads, C2H packets, CQ entries, register
  requests and messages;
- then directed phases: UR completion, a malformed completion followed by
  the real completions arriving late, a kill (timeout quarantine) with late
  delivery, and Bus Master Enable off then on.

Checks:

- the model's TX rules;
- the F7 running count on every event;
- every reorder RAM row against host memory;
- the host's posted-write order against the push order (F8);
- each MSI after a new CQ write of its vector (F9);
- register completions;
- counters and sticky flags.

Fourteen planted RTL bugs were each caught; the table below lists them.

| Mutation | Caught by |
| --- | --- |
| first_row from length instead of Byte Count | event first_row check |
| `CPL_PAD_DW3 = 0` | reorder RAM data |
| armed check removed | event for a killed tag |
| Lower Address check removed | missing error event |
| BME ignored for posted writes | model: request with BME off |
| MSI raised at grant | MSI before its CQ write |
| MSI vector forced to 0 | MSI before its CQ write |
| no store-and-forward | model: TX framing |
| CQ entry with empty 2 | model: `tx_st_empty` |
| ready latency 2 | model: readyLatency 3 |
| 1-DW write data at DW4 always | register read-back data |
| `rq_len` 16 DW dropped | register completion |
| kill not wired | late completion accepted |
| row write on the sop beat | reorder RAM data |

## Standalone fit (2026-11-14)

`scripts/build-goblindma-edge-fit.sh` (`GOBLINDMA_FIT_SEEDS`, heavy lock, compile only,
no assembler). It fits `hardware/goblindma/fit/goblindma_edge_fit_top.sv`, which
registers every edge port in its own domain and puts the data ports on
virtual pins. The constraints are `hardware/goblindma/constraints/goblindma_edge.sdc`:
Gray pointers and mirror words relaxed to ±100 ns, bounded to a 2 ns net
delay and a 2 ns skew, and only the first synchroniser stages cut. The fit
targets 5SGSMD5K1F40C1 with the default fitter effort.
Evidence: `build/vdma-edge-fit.GcCC9K`.

Worst slack in ns, over all four corners:

| Seed | 250 setup | 250 hold | 200 setup | 125 setup | Net delay | Skew |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | +0.596 | +0.058 | +2.319 | +4.785 | +1.222 | +1.734 |
| 2 | +0.865 | +0.058 | +1.993 | +4.815 | +1.262 | +1.638 |
| 3 | +0.934 | +0.055 | +1.771 | +5.002 | +1.317 | +1.588 |

Recovery and removal pass in every domain.

- **Cross-clock paths:** every one is a constrained Gray pointer or mirror
  word; nothing crosses unconstrained.
- **Worst 250 MHz paths:** all are inside `async_fifo` read sides: the
  pointer comparison to the MLAB/M20K read enable (`cp_fifo`, `wd_fifo`,
  `wh_fifo`). This is what review F16 predicted. That is the first place to
  pipeline if the full image is tighter.
- **Size:** the edge is 1,702–1,722 ALMs and 14 M20K (the wrapper and
  virtual pins excluded). Intel's DMA was `altpcieav_256_app` 11,561 +
  `dma_control` 2,866 + `mm_interconnect_1` 2,003 ALMs. Our engine and
  register block are not counted yet.
- **First fit (seed 1, before the fix):** Quartus packed the RX data ranks
  into an `altshift_taps` RAM shift register. `AUTO_SHIFT_REGISTER_RECOGNITION`
  is now off on R0..R3; the three seeds above have none.
- **Register duplication:** Quartus duplicates some Gray-pointer and mirror
  source registers (`~DUPLICATE`). The copies switch on the same edge, so the
  crossing is unchanged.
- **Limits of the measurement:** this is standalone. Placement next to the
  HIP in the full image will be tighter.

## Open before hardware

1. Fit inside the platform image, next to the regenerated HIP.
2. ~~The 200 MHz engine~~: built and simulated with the edge,
   [GOBLINDMA_ENGINE](GOBLINDMA_ENGINE.md).
3. **The 125 MHz register block and completion builder.** The bench has a
   behavioural one.
4. **HIP regeneration in Avalon-ST 256 mode**
   ([LEAN_DMA](LEAN_DMA.md) step 3).
5. **On the card:** the completion pad position (F6), `tx_st_empty` for 4 DW
   (F15), `tx_cred_*` semantics (F5), and MSI ordering inside the HIP (F9).

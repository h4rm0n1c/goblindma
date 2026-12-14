# GoblinDMA engine (200 MHz)

Status (2026-11-14): the engine passes the system simulation together with
the edge, the root-port/HIP model, a behavioural DDR line port and a host
ring driver. It has not been put in the platform image or run on the card.
Spec: [GOBLINDMA_SPEC](GOBLINDMA_SPEC.md). Edge:
[GOBLINDMA_EDGE](GOBLINDMA_EDGE.md). Review findings (F-numbers):
[GOBLINDMA_REVIEW](GOBLINDMA_REVIEW.md).

## Files

| File | Role |
| --- | --- |
| `hardware/goblindma/rtl/goblindma_engine.sv` | tag pool, admission, event checks, timeouts, kills, arbiters |
| `hardware/goblindma/rtl/goblindma_channel.sv` | one channel: ring state machine, H2C or C2H data mover |
| `hardware/goblindma/rtl/goblindma_core.sv` | edge + engine; the unit the platform will instantiate |
| `tests/goblindma/goblindma_engine_tb.sv` | model + `goblindma_core` + DDR model + host ring driver |
| `scripts/sim-goblindma-engine.sh` | `make goblindma-engine-sim`, in `make check` |
| `scripts/gen-goblindma-fit-wrapper.py` | generates `hardware/goblindma/fit/goblindma_core_fit_top.sv` |
| `scripts/build-goblindma-edge-fit.sh` | `GOBLINDMA_FIT_TOP=core` fits the core standalone |

## Structure

- **Channel** (`goblindma_channel`, one per direction): IDLE → FETCH → CHECK →
  DATA → CQ, and STOP after an error.
  - It reserves a CQ slot before it fetches (F14). The descriptor checks
    are in spec section 4.
  - **H2C:** reads of up to `min(MRRS, 512 B)`. Rows are released to DDR in
    request order, two rows per 64 B line. The CQ entry is posted only after
    DDR has acknowledged every line.
  - **C2H:** 64 B DDR line reads go into a 512-row staging FIFO. Posted
    packets of `min(MPS, 256 B)` leave once their rows are staged, and the
    CQ entry follows the last packet through the same posted arbiter (F8).
- **Engine:**
  - **Tag pool:** 32 tags, one per reorder RAM slot.
  - **Admission (F3):** a read goes out only if both completion-space
    totals still fit `cpl_spc_*`. CplH counts 64 B segments, CplD counts
    16 B units.
  - **Event checks (F7):** the tag is waiting, `first_row` equals the
    progress so far, and `last` agrees with the request size.
  - **Timeouts (F4):** a 16-bit tick clock, running only while Bus Master
    Enable is set.
  - **Kill pusher:** disarms quarantined tags in the edge.
  - **Arbiters:**
    - reads: round robin, one grant every other cycle;
    - reorder RAM reads;
    - posted stream: whole packets only;
    - DDR line port: channel 0 writes, channel 1 reads.

## Decisions taken while building it

1. **Error entries always raise the channel's MSI** (when MSI is enabled),
   whatever the descriptor's interrupt flag. The channel stops after an
   error, so a driver waiting on the interrupt would otherwise never wake.
2. **A UR or CA completion releases its admission reservation at once.** It
   ends the request (PCIe completion rules), so nothing more can arrive for
   it. The tag itself stays quarantined. Poisoned, malformed and timed-out
   tags keep their reservation.
3. **Starvation is reported as status 5, not as a hang.** Quarantined tags
   keep their reservations, so enough errors can leave no free tag, or not
   enough completion space for any read. The engine detects the permanent
   case: no tag outstanding that will ever return its reservation, and the
   request still cannot be admitted for 15 cycles. It then raises `starved`
   to the requesting channel.
   - Starved in FETCH: the channel consumes the SQ entry with status 5 and
     cookie 0.
   - Starved in DATA: it fails the descriptor with status 5 and its own
     cookie.
   - Both channels stop as for any other error.

   The simulation found this. With the HIP's completion header space
   reduced to 24, one UR and one timeout hung the H2C channel with no
   status.
4. **Resets (v1.5, superseding the v1 engine reset).** Channel and engine
   resets are requests acknowledged through `RESET_STATUS`
   ([GOBLINDMA_CTRL](GOBLINDMA_CTRL.md#v15-register-and-reset-contract-2026-11-15)).
   - A channel acknowledges once it owns no tag, its DDR accesses are
     answered and every posted packet it was granted is on `tx_st`
     (`posted_done`: the engine's accepted-packet snapshot against the
     edge's sent count). An engine reset acknowledges after both channels and
     a quiescent engine.
   - Timed-out and out-of-order tags stay quarantined until a link-level
     reset (`rst200_n`), which closes the v1 hazard of a late completion
     matching a reissued tag. UR/CA tags are freed.
   - Watchdogs: DDR (2048 ticks, ~10.5 ms on the card) and posted stream
     (9766 ticks, ~50 ms, only while BME is on) raise hard faults, which are
     never acknowledged.
   - C2H drain fix found by the v1.5 bench: a posted packet offered in the
     cycle a stop began could be left offered after the drain while its
     staging rows were dropped, so the arbiter later waited forever for
     them. The drain now waits for the offer to be granted and drops only
     unreserved rows.

## Simulation

`scripts/sim-goblindma-engine.sh` covers five configurations. Rows 1–3 use the
default completion space (CplH 195, CplD 773); the last two each shrink one
limit so that it binds alone.

| MPS | RCB | MRRS | CplH | CplD |
| --- | --- | --- | --- | --- |
| 256 | 64 | 512 | 195 | 773 |
| 128 | 128 | 256 | 195 | 773 |
| 512 | 64 | 512 | 195 | 773 |
| 256 | 64 | 512 | 24 | 773 |
| 256 | 64 | 512 | 195 | 200 |

**System level (`GOBLINDMA_TB_REAL_DDR`).** The same bench, with the card's DDR
chain in place of the behavioural line model, wired as in
`pcie1_inventory_top`: `goblindma_ddr_lease` → `ddr_line_fast_path` → EMIF
model, leases from `ddr_multi_client_memory_service` (page admission), runtime
faults to `ddr_runtime_fault_manager`, the lease flush driven by
`goblindma_top`'s `ln_flush`. Pages 0–4094 are allocated to the DMA client
and page 4095 is not. Phase 5b's write error is therefore a refused lease, as
on the card. The EMIF model has random waitrequest plus refresh-like stall
bursts; DDR stalls (8i, 13a) hold waitrequest. Run at MPS 256 and at this
host's MPS 128 / RCB 128, plus the throughput guard (same floors): large
descriptors 14.98 / 17.62 B per cycle (3.00 / 3.52 GB/s, card 2.85 / 3.49).
Since the registered EMIF command stage (docs/DDR_LINE_FABRIC.md), a write
counts as complete when the stage accepts it, one or two clocks before the
EMIF model stores it. The bench's direct `ddr[]` data check therefore waits,
in the host poller and before reading a CQ entry, until the stage has been empty;
`consume()` stays zero-time so a reset's `forget_host_ring()` cannot run
part-way through it (an earlier draft waited inside `check_data` and lost a CQ
entry that way). Throughput with the stage: unchanged, 14.98 / 17.62 B per cycle.
The drain-fix mutation still ends in the card's hard DDR watchdog fault.


Every configuration runs these phases:

1. 120 random descriptors on both channels (256 B to 64 KiB). Both rings
   wrap several times and about a third of the descriptors interrupt.
2. Invalid descriptor (status 1), the channel staying stopped, channel
   reset.
3. UR on an H2C data read (status 2, tag quarantined, its reservation
   released).
4. Completion timeout (status 3, quarantine, kill, late completions dropped
   and counted by the edge). A follow-up descriptor then expects either
   success or status 5, as the bench predicts from the admission state; a
   status 5 is followed by an engine reset and a check of both channels.
5. DDR read error on C2H, and DDR write error on H2C (status 4).
6. CQ full: with the host not consuming, the engine stops at 15 entries in a
   16-entry CQ and resumes when CQ_HEAD moves (F14).
7. A 64 KiB timeout that quarantines enough tags to starve admission
   (status 5). The engine reset is acknowledged but starvation remains
   (the quarantine persists); a link-level reset of `goblindma_top` (the
   HIP model stays up) clears it, then both channels run again.
8. v1.5 resets: channel reset with the descriptor fetch held (no ack until it
   returns), during H2C data with reads held, during C2H data, with the CQ
   full, and with a small C2H descriptor's rows and CQ entry still in the
   edge behind a stalled TX (the ack waits, and a register read issued then
   completes only after those writes). The acknowledged generation, no CQ
   entry for aborted descriptors and clean traffic afterwards are checked.
9. Engine reset under load on both channels.
10. Timed-out tags held at the host across an engine reset: quarantine
    unchanged, traffic with them still pending (the model fails on a reused
    tag), late completions counted, then a link reset.
11. Soft faults: CQ_HEAD outside the ring and past CQ_TAIL (3), SQ_TAIL
    outside the ring (2), MSI vector 7 at enable (1); each cleared by a
    channel reset.
12. Card range past 4 GiB (status 1).
13. Hard faults: DDR write acknowledgements lost (DDR watchdog, 4) and TX
    stalled with BME on (posted watchdog, 5). The reset is refused; a link
    reset recovers.

Phase 8 also sweeps 48 C2H channel resets across the data phase with TX
70 % back-pressured.

Phase 8j replays the card's reset trial: both rings loaded with 4 KiB
descriptors, then channel 0, channel 1 or the engine reset in turn at a
sweeping delay, 60 rounds; every remaining descriptor must complete and the
next round must run.

Phase 8i resets channel 1 (then the engine) while a C2H DDR line read is
offered and not yet taken, with nothing else outstanding. A standing check
fails whenever a channel offers a line outside `S_DATA`/`S_FAULT`. This is
the defect the card's reset trial found on 2026-11-15 (rounds 21 and 51:
channel 1 DDR watchdog, FAULT `0x195b0164`). The C2H drain did not wait for
the offered line: the channel left `S_DATA` with `ln_valid` still high, the
line port then took an uncounted read, and the next session waited for ever.
Without the fix (`!ln_valid` in the C2H `data_drained`) the bench reproduces
the card's fault (FAULT `0x03140164`, hard code 4 in state 6).

Mutation checks (run by hand on the final RTL, 2026-11-15, MPS 256
configuration, seed 7). Each of these makes the bench fail:

- removing the posted-drain gate on the reset acknowledgement;
- removing the completion-ordering wait;
- letting a hard fault be reset;
- clearing the quarantine on engine reset;
- dropping staging rows while a posted offer is pending.
- removing `!ln_valid` from the C2H `data_drained` (phase 8i and the line-offer
  check). With the real DDR chain, phases up to 8i do **not** catch it: the
  lease adapter takes lines at once, so the offered-but-not-taken window only
  opens at a descriptor start while the adapter is busy with the other
  channel's new page. Phase 8j (below) replays the card's reset trial and
  catches it in that mode (hard DDR watchdog in state 6, as on the card).

Two guards are redundant, so removing either one does not fail the bench:

- **The doorbell-check pause during a reset request.** Without it, a false
  soft fault appears and the reset clears it.
- **`!pp_valid` in `data_drained`.** A pending offer always has staged rows.

Both stay in as defence in depth.

The checks:

- **Model:** every TX rule, including the `ko_cpl_spc` CplH/CplD accounting.
- **CQ entries:** every field (bytes, cookie, status, `sq_head`, phase).
- **Data:** every H2C line in card DDR against the host source, and every
  C2H byte in host memory against card DDR.
- **MSI:** per vector, never more than the interrupting entries and never
  none when one is due.
- **At the end:** engine idle and no stray events.

Mutations: 18 planted RTL bugs, each run against a configuration where it
can show. Every one is caught.

| Mutation | Caught by |
| --- | --- |
| CQ phase never toggles | host never sees the entries (timeout) |
| CQ `sq_head` not advanced | CQ `sq_head` field |
| host alignment check removed | model: request crosses 4 KiB |
| DDR read error ignored | C2H descriptor never completes |
| DDR write error ignored | CQ status |
| error does not stop the channel | stopped channel processed a descriptor |
| C2H byte count halved | CQ bytes |
| H2C line halves swapped | DDR data |
| errors interrupt only on the flag | no MSI for an error entry |
| timeout not quarantined | engine not idle at the end |
| timeout kill not sent | late completions not counted by the edge |
| reorder RAM data one cycle early | first CQ entry wrong |
| UR not quarantined | tag never freed (hang) |
| admission ignores CplH (CplH 24) | model: CplH overcommitted 32/24 |
| admission ignores CplD (CplD 200) | model: CplD overcommitted 224/200 |
| starvation never reported | descriptor never completes |
| starvation ignored in DATA | descriptor never completes |
| UR reservation kept | reservation check after UR |

Note: with the default completion space, CplH and CplD bind at almost the
same point (24 reads of 512 B), so removing either check alone is invisible
there. The two shrunk configurations exist for that reason.

## Standalone fit

`GOBLINDMA_FIT_TOP=core scripts/build-goblindma-edge-fit.sh`: edge + engine, every
port registered in its own domain, virtual pins, 5SGSMD5K1F40C1, compile
only.

Evidence: `build/vdma-core-fit.fCdBsC` (final RTL). Worst slack in ns over
all four corners:

| Seed | 250 setup | 250 hold | 200 setup | 200 hold | 125 setup | Net delay | Skew | Core ALMs (edge / engine) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | +0.760 | +0.064 | +0.460 | +0.056 | +5.806 | +1.096 | +1.633 | 4,516 (1,307 / 3,209) |
| 2 | +0.767 | +0.033 | +0.364 | +0.054 | +5.082 | +1.132 | +1.700 | 4,545 (1,299 / 3,245) |
| 3 | +0.607 | +0.048 | +0.425 | +0.057 | +5.461 | +1.303 | +1.645 | 4,540 (1,306 / 3,234) |

- **Recovery and removal** pass in every domain.
- **Memory:** 23 M20K.
- **Unconstrained paths:** only the wrapper's virtual pins.
- **For comparison:** Intel's AVMM DMA was about 16.4k ALMs
  (`altpcieav_256_app` + `dma_control` + `mm_interconnect_1`).
- **Worst 200 MHz paths:** single-cycle event handling in the engine:
  - `ev_fifo` read data → progress table `t_prog`;
  - `t_prog` → the quarantine bits;
  - the order FIFO → the `t_cplh` RAM.

  If the platform fit is tighter, the first fix is to register the event
  one stage before the check.
- **An earlier run** (seed 1, before the starvation fix) gave +0.328 ns at
  200 MHz on the same path.
- **Limit of the measurement:** standalone, as with the edge. The register
  block is not included.

## Throughput

`scripts/sim-goblindma-engine.sh` ends with a `+perf` run: no backpressure, a
fixed host completion latency (40 and 300 HIP cycles), one 256 KiB descriptor
and 64 × 4 KiB per direction, MPS 128 / MRRS 512. It fails below 14.5 (H2C)
or 17.0 (C2H) bytes per 200 MHz cycle.

| | Card, C2YqM3 | Simulation, before | Simulation, after the fix |
| --- | --- | --- | --- |
| H2C, one large descriptor | 2.45 GB/s | 2.61 (13.0 B/cycle) | 3.08 (15.4) |
| C2H, one large descriptor | 3.17 GB/s | 3.17 (15.9) | 3.52 (17.6); 4.86 at MPS 256 |

Before the fix both ceilings were independent of host latency, MPS and MRRS
(simulation), so they were in the data movers:

- **C2H:** the staging FIFO took one row every other cycle (a write pulse
  that had to clear first), and the hold register accepted the next DDR line
  only after both rows had left. That is 4 cycles per 64 B line, exactly the
  measured 16 B/cycle. Now one row per cycle, and the next line is taken in
  the cycle the previous high row leaves.
- **H2C:** the reorder-RAM release requested one row, waited for the grant,
  then requested the next. Now it re-requests on the grant (`rel_cont`)
  under the same line-reservation rule.

Per-descriptor cost on the card (16 MiB at 4 KiB to 16 MiB descriptors,
evidence `<archive>`): 1.93 µs H2C and 1.15 µs C2H, from the serial
FETCH → DATA → CQ channel. A descriptor prefetch would remove it; large
descriptors avoid it now.

Build `1HNa59` (2026-11-14, `CATAPULT_GOBLINDMA=1` with this fix) meets timing:
setup +0.130, hold +0.020, recovery +0.868, removal +0.080 ns; goblindma CDC PASS
(net delay worst +0.456, skew worst +1.270 ns); SOF
`2c13e4769fb86d60ea7d64d8b45f61232c2af4f303e197be85f986690f0788fc`. On the
card (CONFIRMED, 16 MiB in 16 MiB descriptors): **H2C 2.85 GB/s, C2H 3.50 GB/s**
(from 2.45 / 3.17). Per-descriptor cost is unchanged for H2C (1.9 µs) and
0.93 µs for C2H. Evidence `<archive>`.

Remaining limits (simulation): C2H about 4 cycles per posted packet; H2C the
per-tag pop bubble and the two-line release buffer.

## Open before hardware

1. ~~The 125 MHz register block~~: built, [GOBLINDMA_CTRL](GOBLINDMA_CTRL.md).
2. **HIP regeneration and platform integration:** done in source,
   [GOBLINDMA_PLATFORM](GOBLINDMA_PLATFORM.md). The fit result is recorded
   there.
3. ~~The DDR line port adapter~~: `goblindma_ddr_lease`. A lease refusal or DDR
   error comes back per line (`ln_rerr`/`ln_werr`), and the engine reports
   it as status 4. `ln_flush` (asserted by a link-level reset since v1.5)
   drains lines still in flight, so none reaches the next session.
4. **On the card:** everything the edge lists, plus the timeout value
   (50 ms default) against real host completion latency.

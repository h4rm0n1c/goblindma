# GoblinDMA v2: architecture and cycle model

**Superseded 2026-11-18** by the [GoblinDMA plan (v1.5 + 2.5)](GOBLINDMA_PLAN.md). No v2 RTL was written. Kept as a record.

Status (2026-11-14): design and model only. No v2 RTL exists, nothing here
has been fitted or run on the card. v1 ([GOBLINDMA_SPEC](GOBLINDMA_SPEC.md),
[GOBLINDMA_ENGINE](GOBLINDMA_ENGINE.md), [GOBLINDMA_EDGE](GOBLINDMA_EDGE.md))
is the measured data point. The model is in `tools/goblindma_model/`
(`python3 tools/goblindma_model/run.py`); its output for this document is
`build/vdma-v2-design/model-run.txt`.

Labels: CONFIRMED (our card, our simulation or our source), INFERRED,
UNVERIFIED, UNKNOWN. "Model" numbers are INFERRED by construction, however
well the model reproduces v1.

## 1. Result in brief

| Question | Answer | Label |
| --- | --- | --- |
| Does the model reproduce v1 in simulation? | Yes: 28 configurations, worst residual 2.7 % (gate 5 %) | CONFIRMED against Verilator |
| Does it reproduce the card? | 16 MiB: C2H +1.7 / +1.0 %, H2C +12.4 / +10.0 % uncalibrated. One **card-side** parameter brings H2C to −0.1 % (fit) and −0.1 % (holdout). No host-side parameter can do it (section 2.2) | CONFIRMED residuals; the parameter's mechanism is UNKNOWN |
| What bounds a 256-bit Avalon-ST HIP? | (card figure omitted) at MPS 128 and 7.11 at MPS 256, per direction: a 128 B packet takes 5 beats | CONFIRMED arithmetic |
| Can any design reach (card figure omitted) H2C in the `+perf` bench as written? | No. The bench's RX driver idles 25 % of cycles; its supply ceiling is 4.59 (MPS 128) and 4.90 (MPS 256) GB/s | CONFIRMED in source, ceiling from the model |
| Chosen v2 | 512-bit line-native engine on the 200 MHz AFI clock, a continuous (back-to-back) TX former in the 250 MHz edge, 64 reorder slots behind 32 tags, descriptor prefetch | design |
| v2 predicted, simulation, steady state | C2H (card figure omitted) (MPS 128 / 256). H2C (card figure omitted) at 300-cycle latency with the RX idle removed; (card figure omitted) in the bench as written | model |
| v2 per-descriptor cost | 0.01 to 0.03 µs at 300-cycle latency (v1: 3.4 H2C, 1.4 C2H in the same bench) | model |

## 2. The gate: v1 reproduced

### 2.1 Simulation

Reference: Verilator `+perf` runs, seed 7, bytes per 200 MHz cycle. Before
the fix: `build/vdma-perf.UKEekO/perf*.log`. After: `build/vdma-v2-design/ref-after-*.log`
(unmodified bench and RTL, run for this task to add MRRS 256).

| RTL | Configurations | Quantities | Worst residual |
| --- | --- | --- | --- |
| before the fix | MPS 128/256, MRRS 256/512, latency 40/300, both directions (12; MPS 256 with MRRS 256 was never run) | 256 KiB × 1; 4 KiB × 64 where recorded | −1.6 % |
| after the fix | the same, all 16 | 256 KiB × 1 and 4 KiB × 64 | +2.7 % (H2C 4 KiB, MPS 128, MRRS 256, latency 40) |

Median absolute residual is 0.3 %. The full table is printed by the runner.
The pre-fix RTL was not preserved; its movers are reconstructed from the
"Throughput" section of GOBLINDMA_ENGINE (INFERRED), and they reproduce the
recorded pre-fix runs to 1.6 %.

### 2.2 Card

MB/s, 16 MiB total, MPS 128, MRRS 512 (`docs/STATUS.md`).

| RTL | Descriptor | Dir | Card | Model, uncalibrated | Model, calibrated |
| --- | --- | --- | --- | --- | --- |
| after | 16 MiB | H2C | 2,848 | 3,200 (+12.4 %) | 2,845 (−0.1 %) fit |
| after | 16 MiB | C2H | 3,497 | 3,556 (+1.7 %) | 3,556 (+1.7 %) |
| before | 16 MiB | H2C | 2,449 | 2,695 (+10.0 %) | 2,446 (−0.1 %) holdout |
| before | 16 MiB | C2H | 3,167 | 3,200 (+1.0 %) | 3,200 (+1.0 %) |
| after | 64 KiB | H2C / C2H | 2,641 / 3,459 | 2,910 / 3,547 | 2,630 (−0.4 %) / 3,547 (+2.5 %) |
| after | 4 KiB | H2C / C2H | 1,220 / 1,954 | 1,236 / 1,927 | 1,236 (+1.3 %) / 1,927 (−1.4 %) |
| before | 4 KiB | H2C / C2H | 1,137 / 1,677 | 1,156 / 1,681 | 1,156 (+1.6 %) / 1,681 (+0.2 %) |

Calibrations, both stated in `run.py`:

- **A, card side: the DDR line port stalls 38 engine cycles per 4 KiB page.**
  Fitted on one number (after-fix H2C, 16 MiB). It then predicts the pre-fix
  H2C to −0.1 % and leaves C2H unchanged, as measured: v1 C2H has slack in
  front of the edge, v1 H2C has its release loop closed through `ln_ready`.
  That asymmetry is the evidence that the missing 7 to 12 % is on the DDR
  side (INFERRED). Candidates: the lease lookup at each page, EMIF
  `waitrequest`, refresh. Which one is UNKNOWN; a distributed stall of the
  same total fits equally well.
- **B, host side: 200 HIP cycles (0.80 µs) from MRd to first completion,
  oldest read served first.** It matters only below 16 MiB. One value fits
  six small-descriptor numbers (both directions, both RTL versions) within
  2.5 %. Host latency ≈ 0.8 µs is therefore INFERRED, not measured.

**Deviation from the brief.** The brief asked for a single host-side
calibration for the large-descriptor numbers. None exists: v1 H2C is limited
inside the engine at 16.0 B/cycle and does not respond to host supply (RX
idle 0 / 25 / 50 % gives 16.00 / 16.00 / 15.28 B/cycle). Uncalibrated, H2C
misses the 10 % gate by 2.4 points; with calibration A the gate passes at
1.7 %. The measurement that settles A is the stall counters of section 7 (or,
today, the adapter's `lookups` counter and a count of `ln_valid && !ln_ready`
cycles over one 16 MiB transfer).

## 3. Bounds and v1's limits

### 3.1 Bounds per direction, GB/s

| | MPS 128 | MPS 256 | Label |
| --- | --- | --- | --- |
| Gen3 x8 after 128b/130b | 7.877 | 7.877 | CONFIRMED arithmetic |
| Link, MWr (4 DW header, STP + LCRC 8 B, 2 % DLLP/SKP assumed) | 6.50 | 7.06 | INFERRED (the 2 %) |
| Link, CplD at MPS size (3 DW header) | 6.68 | 7.16 | INFERRED |
| Link, CplD if the host splits every 64 B (RCB) | 5.88 | 5.88 | INFERRED; the host's split size is UNKNOWN |
| **Avalon-ST 256, one TLP per sop beat: MWr or MPS-sized CplD** | **6.40** | **7.11** | CONFIRMED arithmetic (16 B header + payload, rounded up to 32 B beats) |
| Avalon-ST 256, 64 B completions (3 beats each) | 5.33 | 5.33 | CONFIRMED arithmetic |
| DDR, both directions together (64 B per AFI cycle) | 12.8 | 12.8 | CONFIRMED arithmetic; refresh and read/write turnaround not subtracted (UNKNOWN) |

So the Avalon-ST interface, not the link, is the bound at MPS 128, and both
are within 1 % at MPS 256. The HIP's "multiple packets per cycle" option
would lift the MPS 128 bound to the link's 6.5 (UNVERIFIED that this HIP
variant offers it; not used in v2).

**Completion buffer and tags against host latency.** The Low preset holds
773 × 16 B = 12,368 B of completion data and 195 headers (CONFIRMED,
`ko_cpl_spc`). Reads whose completions have not arrived must fit, so
throughput ≤ 12,368 B ÷ round-trip latency: (card figure omitted) at 0.64 µs, 10 at 1.2 µs,
5.2 at 2.4 µs. v1 returns the reservation only when the tag is drained in
order, which shortens that window further. 32 tags × 512 B = 16 KiB is a
looser limit than the buffer at MRRS 512 and the tighter one at MRRS 256
(8 KiB).

**The bench.** `+perf` sets no backpressure on TX and DDR, but leaves
`bfm.rx_gap_pct = 25`, picks a random pending read each cycle and splits
completions at random RCB multiples (CONFIRMED, `tests/goblindma/goblindma_hip_bfm.sv`).
Supply ceilings from the model, H2C GB/s:

| Bench | MPS 128 | MPS 256 |
| --- | --- | --- |
| as written | 4.59 | 4.90 |
| RX idle 0 % | 6.08 | 6.49 |
| RX idle 0 %, MPS-sized completions | 6.43 | 7.03 |

### 3.2 v1's limits ranked (model, MPS 128, MRRS 512, steady state)

| Step | H2C GB/s | C2H GB/s | Mechanism (source) |
| --- | --- | --- | --- |
| v1 as built | 3.20 | 3.56 | H2C: `lines_res` allows two lines in an 8-cycle RAM → assemble → DDR loop, 2 lines per 8 cycles. C2H: `goblindma_edge_tx` grants, sends, then settles 3 cycles: rows + 5 HIP cycles per packet |
| remove that limit | 4.55 | 4.27 | H2C: the bench's RX supply. C2H: the posted-stream FSM, rows + 2 cycles per packet |
| and the next | 5.12 | — | H2C with RX idle 0: per-tag pop bubble, 20 cycles per 16 rows |
| 256-bit rows at 200 MHz, no bubbles | 6.40 | 6.40 | equals the ST bound at MPS 128 (no headroom), 10 % under it at MPS 256 |
| Per-descriptor serial cost, latency 40 / 160 / 300 (bench host) | 1.33 / 2.30 / 3.42 µs | 0.33 / 0.81 / 1.37 µs | FETCH → DATA → CQ one at a time: H2C pays the host latency twice, C2H once |

The card's fitted 1.9 µs (H2C) and (card figure omitted) µs (C2H) are this cost at the
host's latency: under calibration B the model reproduces the card's 4 KiB
rates within 1.6 % (section 2.2).

## 4. v2 architecture

### 4.1 Block diagram

```
                 250 MHz coreclkout (thin edge)        |   200 MHz AFI (engine)                      DDR
 HIP rx_st --> R0..R4 parse/check --> reorder RAM -----|--> in-order drain --> 16-line FIFO --> lease adapter --> line fast path
               (as v1)  | tagtab      2 x 256b banks   |    512 b, 1 line/cycle                     (goblindma_ddr_lease)
                        | {rows,slot} 64 slots x 512 B |         ^
                        +--> event FIFO ---------------|--> event check (2 stages) --> tag/slot pool, admission, timeouts, kills
                                                       |         |                         ^
 HIP tx_st <-- beat reg <-- continuous former <--------|-- read records (MRd) <------------+-- H2C issue <-- desc FIFO <-- prefetch
   (at HIP)       ^            ^                       |                                                                    (per channel)
                  |            +-- header FIFO <-------|-- packet headers, CQ entries <-- retire (CQ in descriptor order)
                  +--------------- line FIFO 512 b <---|-- packetiser <-- 16-line staging <-- DDR reads, 1 line/cycle <-- C2H issue
 BAR0/BAR2 requests, completions, MSI: as v1 (125 MHz register block, platform control unchanged)
```

### 4.2 Decisions

| Topic | v1 | v2 | Why |
| --- | --- | --- | --- |
| Engine data width and clock | 256-bit rows, 200 MHz | 512-bit lines, 200 MHz AFI | 64 B/cycle = 12.8 GB/s, 1.8× to 2× the ST bound, so DDR stalls and bubbles are recovered. No crossing to the DDR line port |
| Handshakes | request/grant per row, line, packet, tag | FIFO pushes with reserved space; counters decide | removes every per-unit bubble found in v1 |
| Reorder RAM | 512 × 256, {tag, row} | two 256-bit banks (even and odd rows), 512 deep each, {slot, line}; read side returns a whole line | the 250 MHz side still writes one row per beat with fixed wiring; the 200 MHz side reads 64 B per cycle |
| Tags and slots | 32 tags = 32 slots, tag held until drained | 32 tags, 64 slots of 512 B; a tag is reusable when its last completion has arrived, its slot when drained in order | out-of-order hold no longer consumes tags; same 14 M20K hold 32 KiB. At MRRS 256: 128 slots of 256 B |
| Completion admission | reservation returned when the tag is drained | returned when the request's last completion event reaches the engine | exact for the HIP buffer and never ahead of the bench model's own accounting, so the F3 checks carry over. Per-event return would give 3 % more at 300 cycles and is rejected by the bench model |
| Edge TX former | grant, beats, 3 settle | prepared-header stage decides the next packet during the current one; eop beat followed by sop beat | 1 idle beat per packet already costs 17 % at MPS 128 (5.33 GB/s) |
| TX data FIFO | 256-bit rows | 512-bit lines, popped every second beat | engine side can push 64 B/cycle |
| Headers | per packet through request/grant | per packet, pushed by a counter stage in the engine; store-and-forward by counting, as v1 | keeps address arithmetic off the 250 MHz clock |
| Descriptors | fetch one, run it, post CQ | prefetch up to 8 per read into a 16-entry FIFO per channel; issue runs on across descriptor boundaries; CQ entries retire in order | per-descriptor cost becomes one TX beat |
| Event check | one cycle (v1's worst 200 MHz path) | two stages, stall one cycle on a same-tag back-to-back | timing |

### 4.3 Clock domains and crossings

| Crossing | Primitive | Width | Constraint |
| --- | --- | --- | --- |
| events, BAR requests 250 → 200 / 125 | `async_fifo` (as v1) | 18, RQ_W | Gray pointers: net delay and skew bounds, first stage cut |
| read records 200 → 250 | `async_fifo` | 73 + 7 (slot) | same |
| packet headers 200 → 250 | `async_fifo` | 75 | same |
| **TX lines 200 → 250** | `async_fifo`, M20K | 512 | same; the data is RAM output, read only after the pointer has crossed |
| reorder RAM 250 write → 200 read | dual-clock M20K | 2 × 256 | read only after the event has crossed (v1 rule, eop push) |
| kills, counters, cfg, credits | `async_fifo` / `word_mirror_cdc` (as v1) | | bundled words bounded |
| engine ↔ DDR line port | none (same AFI clock) | 512 | — |

No clock-group cuts. `scripts/check-line-fabric-cdc.tcl`-style post-fit checks
cover the two new FIFOs.

### 4.4 Cycle budget

Engine cycles are 5 ns, HIP cycles 4 ns.

| Stage | Per 64 B line | Per packet / read | Per descriptor | Capacity |
| --- | --- | --- | --- | --- |
| H2C read issue (registered admission, as v1) | — | 2 engine cycles per MRd | 0 | 256 B/cycle at MRRS 512 |
| RX edge R0..R4, reorder write | 2 HIP beats | header beat shared | — | ST bound |
| Event check | — | 1 engine cycle per completion (2-stage pipe) | — | 200 M completions/s vs 83 M at 64 B |
| In-order drain (RAM read latency 3) | 1 | +1 when the head slot changes | 0 | 56.9 B/cycle |
| DDR write (lease adapter) | 1 | — | — | 64 B/cycle less stalls |
| C2H DDR read issue | 1 | — | 0 | 64 B/cycle less stalls |
| Staging → packetiser → line FIFO | 1 | header in parallel | +1 for the CQ word | 64 B/cycle |
| Edge TX former | 2 HIP beats | +1 HIP beat (header) | +1 HIP beat (CQ) | (card figure omitted) |
| Descriptor prefetch | — | — | 1 MRd per ≤ 8 descriptors, 4 cycles check | — |

### 4.5 Buffers

| Buffer | Size | Reasoning | Cost |
| --- | --- | --- | --- |
| Reorder RAM | 64 × 512 B = 32 KiB | (card figure omitted) × 1.2 µs = 7.7 KiB in flight, plus out-of-order hold. Model peak: 25 slots with an in-order host at 200 cycles; the bench's random service fills all 64 at latency 40 ("no slot" in up to 9 % of cycles, rate still at the bench ceiling) and peaks at 42 at latency 300 | 14 M20K |
| Completion reservation | HIP's 12,368 B / 195 headers | sets the latency knee (section 5.2); the Balanced or High RX-buffer preset would move it (UNVERIFIED cost) | — |
| TX line FIFO | 512 lines (M20K minimum depth) | needs 2 packets + crossing ≈ 16 lines; the rest is free elasticity | 13 M20K |
| C2H staging | 16 lines, MLAB | one MPS 256 packet (4 lines) plus pipeline; whole packets leave it, so an error never strands half a packet in the crossing | ~260 ALMs |
| H2C output FIFO | 16 lines, MLAB | RAM latency 3 + lease stage, read issue reserved against it | ~260 ALMs |
| DDR read responses | lease adapter's 256-line FIFO (exists) | elasticity for DDR latency 8 to 37 cycles | existing |
| Descriptor FIFO | 16 per channel, MLAB | (card figure omitted) × 1.2 µs ÷ 4 KiB = 2 descriptors ahead; 16 for margin | small |

### 4.6 Descriptor prefetch and ordering rules

1. Prefetch reads only entries between the fetch pointer and `SQ_TAIL`,
   never across the ring wrap, up to 8 per MRd, one fetch outstanding per
   channel. Nothing speculative is read.
2. A CQ slot is reserved for every descriptor before its fetch (F14 extended:
   fetched + in flight < free CQ entries).
3. Descriptors are checked (spec section 4) before they enter the FIFO. An
   invalid one travels as a marker and posts status 1 in its turn.
4. Data stages run descriptors in SQ order and do not wait at boundaries.
5. H2C: slots drain in request order across descriptors. The CQ entry of
   descriptor n is posted after DDR acknowledged all its lines and after the
   entry of n−1 (F8 for H2C, unchanged).
6. C2H: the CQ entry is the next word in the same line FIFO after the
   descriptor's last packet (F8, unchanged). H2C CQ entries join that stream
   between packets.
7. `sq_head` in a CQ entry and the `SQ_HEAD` register keep their meaning: the
   head after that descriptor. Prefetched descriptors are not consumed until
   their own entry.

### 4.7 Safety properties

| Property | How v2 keeps it |
| --- | --- |
| Fail closed | Unchanged checks in the edge (armed tag, status, lengths, Lower Address) and the engine (F7 progress). Anything unexpected is an error event, never data |
| Every read accounted for | The pool tracks each tag from issue to last completion or timeout; `STATUS.idle` needs no tag outstanding and no slot undrained. Prefetch reads are ordinary pool reads |
| Quarantine (F4) | Per tag, as v1: timeout, error or progress mismatch quarantines the tag until engine reset and kills it in the edge. Early reuse applies only to tags that completed successfully. A quarantined tag's slot is released (its data is discarded by the drain), its reservation is kept, except after UR/CA |
| One page authority | Every line still goes through `goblindma_ddr_lease` and the fast path. The engine never forms a DDR address outside a descriptor's range |
| Error stops the channel | The failing descriptor posts its status in order and the channel stops. Younger descriptors post nothing; their reads are drained or timed out, their slots discarded |
| What younger descriptors may have done | C2H: nothing reaches host memory after the failing descriptor's last good packet (the DDR error is seen in order, before staging). H2C statuses 2, 3, 5: no younger line reaches DDR (the drain stops in order). **H2C status 4** (DDR write error reported late): lines of younger descriptors may already be written to their own card pages. See open question 1 |
| Starvation (status 5) | As v1, counting tags and slots |
| Engine reset | As v1: pool, slots, prefetch FIFOs and channels to reset; `ln_flush` drains the adapter; the edge keeps the link. The same caution holds for late completions after reset |
| BAR0 path | Not touched |

### 4.8 Register additions (BAR2, all read-only, additive)

`VERSION` becomes 1.1 and `CAPS` gains bit "perf block present". Counters are
32-bit, free-running in their own domain and read through one selected-word
mirror (index register at 0x040, value at 0x044), so the cost is the counters
plus one 32-bit crossing.

| Index | Counter | Confirms |
| --- | --- | --- |
| 0 | engine cycles with a channel busy | denominators |
| 1–2 | H2C lines written, C2H lines posted | rates without host timing |
| 3–8 | H2C stall cycles, one reason per cycle: no descriptor, no tag, no slot, no completion space, head slot incomplete, DDR not ready | which window binds; calibration A |
| 9–12 | C2H stall cycles: no descriptor, DDR read credit or not ready, staging empty, line FIFO full | DDR against link |
| 13–15 | edge TX: beats sent, idle with a packet waiting, `tx_st_ready` low | link and host backpressure |
| 16–18 | edge RX: beats, completions, completion bytes | the host's completion size (64 B or MPS) |
| 19–21 | sampled read latency: count, sum, maximum (issue to last completion, engine cycles) | calibration B |
| 22–23 | lease lookups (exists in the adapter), peak slots in use | page stall, reorder sizing |

## 5. v2 in the model

Assumptions the model makes (all in `goblindma_model.py`): crossings take 5 HIP or
4 engine cycles; DDR as in the bench (write report 5 to 24 cycles, read 8 to
37, in order); one direction at a time, as `+perf` does; the host model is the
bench's unless stated; v2 stage latencies as in section 4.4; the edge former
has zero idle beats; no `tx_st_ready` backpressure.

### 5.1 Against the targets (GB/s; steady state unless stated)

| Condition | Target | H2C | C2H |
| --- | --- | --- | --- |
| MPS 128, MRRS 512, latency 40 / 300, bench as written | 5.5 | 4.58 / 4.56 (bench ceiling 4.59) | 6.40 / 6.40 |
| same, RX idle 0 % | 5.5 | 6.08 / 5.88 | 6.40 / 6.40 |
| MPS 256, MRRS 512, latency 40 / 300, bench as written | 6.0 | 4.86 / 4.88 (ceiling 4.90) | 7.11 / 7.11 |
| same, RX idle 0 % | 6.0 | 6.49 / 6.20 | 7.11 / 7.11 |
| 256 KiB × 1 including start-up, RX idle 0 %, latency 300, MPS 128 / 256 | — | 5.49 / 5.70 | 6.16 / 6.81 |
| 4 KiB × 64, latency 300, MPS 128, as written / RX idle 0 % | 4.0 | 4.24 / 5.33 | 6.10 |
| Per-descriptor cost, latency 300 | ≤ 0.2 µs | 0.02 µs | 0.01 µs |
| MRRS 256, latency 300, RX idle 0 %, MPS 128 / 256 | — | 4.87 / 5.04 (32 tags × 256 B bind); 5.90 with 64 tags | 6.40 / 7.11 |

C2H meets every target. H2C meets them once the bench stops idling its RX
driver; in the bench as written no design can (section 3.1). Seeds 1, 2, 3, 7
give 5.84 to 5.88 and 6.19 to 6.24 for the two H2C steady numbers at 300
cycles.

### 5.2 Sensitivity (H2C steady, RX idle 0 %, random completions, MRRS 512)

| Host latency, HIP cycles | 40 | 160 | 300 | 450 | 600 | 900 |
| --- | --- | --- | --- | --- | --- | --- |
| MPS 128 | 6.08 | 6.07 | 5.88 | 4.90 | 4.03 | 2.91 |
| MPS 256 | 6.49 | 6.49 | 6.20 | 5.13 | 4.18 | 2.99 |

The knee near 350 cycles (1.4 µs) is the HIP completion buffer, not tags or
slots. With an in-order host the model holds 6.40 to 400 cycles and gives 4.78
at 600.

| Variant, latency 300 | H2C 128 | H2C 256 | C2H 128 | C2H 256 |
| --- | --- | --- | --- | --- |
| chosen | 5.88 | 6.20 | 6.40 | 7.11 |
| reservation returned per completion event | 6.05 | 6.41 | 6.40 | 7.11 |
| 32 slots, tag held until drained | 5.63 | 5.78 | 6.40 | 7.11 |
| and v1's reservation rule | 4.77 | 4.62 | 6.40 | 7.11 |
| 64 tags (HIP option, UNVERIFIED) | 5.88 | 6.20 | 6.40 | 7.11 |
| edge former with 1 idle beat per packet | 5.88 | 6.20 | 5.33 | 6.40 |
| DDR stall of calibration A | 5.88 | 6.18 | 6.40 | 7.11 |
| no descriptor prefetch, 4 KiB × 64 | 1.61 | 1.64 | 3.11 | 3.12 |

### 5.3 Predicted on the card (calibrations A and B, in-order host)

| MPS / MRRS | Host completion size | H2C steady (4 KiB) | C2H steady (4 KiB) |
| --- | --- | --- | --- |
| 128 / 512 | 128 B | 6.40 (5.98) | 6.40 (6.15) |
| 128 / 512 | 64 B | 5.33 (5.03) | 6.40 (6.15) |
| 256 / 512 or 256 | 256 B | 7.11 (6.59) | 7.11 (6.81), link bound 7.06 |
| 256 / 512 | 64 B | 5.33 (5.03) | 7.11 (6.81) |

Not modelled and therefore UNKNOWN on the card: `tx_st_ready` and credit
backpressure, how fast the host's memory absorbs writes, the host's
completion size, both directions at once (they share the EMIF's (card figure omitted) and
the TX stream), IOMMU effects at these rates.

## 6. Alternatives

| | A: 512-bit engine at 200 MHz AFI (chosen) | B: 256-bit engine on 250 MHz coreclkout | C: 256-bit engine at 200 MHz, v1 with the bubbles removed |
| --- | --- | --- | --- |
| Engine capacity | (card figure omitted) | (card figure omitted) | (card figure omitted) |
| Headroom over the ST bound, MPS 128 / 256 | 100 % / 80 % | 25 % / 12 % | 0 % / −10 % |
| Model, C2H 128 / 256 | 6.40 / 7.11 | not modelled; 8.0 capacity is above the bound | 6.40 / 6.40 |
| Model with the DDR stall of calibration A | 6.40 / 7.11 | not modelled; DDR sits behind a crossing with its own stalls | 5.00 / 5.00 |
| Crossings | TX lines, events, records (as v1 plus width) | none to the HIP, but all DDR traffic and the lease handshake cross 250 ↔ 200: the old PCIe-clock line fabric again | as v1 |
| Timing risk | 512-bit register-to-RAM paths at 5 ns: wide but shallow. Edge grows by a line-to-beat mux | every engine path at 4 ns next to the HIP. The platform closed coreclkout at +0.13 ns with only the thin edge there | lowest |
| Card rule "application off coreclkout" | kept | broken | kept |
| Resources (estimate) | ~7.0–7.5k ALMs, ~29 M20K | similar logic, plus two 512-bit DDR crossings (~26 M20K) | ~5k ALMs, 23 M20K |
| Verdict | chosen | rejected: timing and the card rule, for no throughput gain | rejected: no headroom, fails 6.0 at MPS 256 with any stall |

A fourth option, the HIP's multiple-packets-per-cycle mode, attacks the ST
bound itself at MPS 128 (6.40 → about 6.5, the link). It needs a HIP
regeneration and a second sop position in both edge directions for 2 %; left
out.

## 7. Timing and resources (estimates, INFERRED until fitted)

| Path | Clock | Depth estimate | Risk | Mitigation |
| --- | --- | --- | --- | --- |
| line FIFO read side → line-to-beat mux → beat register at the HIP | 250 | RAM output register, 3:1 mux of 256 bits, 1 level | medium: 256 wide, must sit within a few columns of the HIP | 2-entry output skid so FIFO control is off the beat path; location-constrain the beat register as v1's `tx` rank |
| `async_fifo` pointer compare → RAM read enable | 250 | v1's worst 250 MHz path (+0.6 ns standalone) | medium | read-ahead into the skid; compare registered |
| next-packet decision at eop | 250 | must be 1 level | medium | prepared-header stage holds `next_valid`, header and line count ready before the last beat |
| store-and-forward count (written − taken ≥ lines) | 250 | 10-bit subtract and compare | low | two registers, pessimistic, as v1 |
| event → progress table → quarantine | 200 | v1's worst 200 MHz path (+0.36 to +0.46 standalone, +0.13 in the platform) | high if left single-cycle | two stages |
| admission (13-bit add and compare), first free tag | 200 | 4–5 levels | low | registered, as v1; slots come from a free FIFO, not a priority encoder |
| order FIFO head → slot done bit → RAM address | 200 | 3–4 levels | medium | register the address; the bubble on a slot change pays for it |
| 512-bit lines between the HIP side and the DDR side of the die | 200 | 0 levels, long routes | medium | one register rank at each end; latency is free |
| stall-reason encode into 12 counters | 200 | 3 levels + 32-bit increment | low | register the reason first |

Resources: v1 core is 4.5k ALMs (edge 1.3k, engine 3.2k) and 23 M20K. v2
estimate: edge ~2.2k (line-to-beat mux, skid, slot field), engine ~4.5–5.3k
(two prefetchers, slot pool, three 512-bit register ranks, two 16-line MLAB
FIFOs, counters ~0.5k), 29 M20K (reorder 14, line FIFO 13, small 2). That is
about 1.6× v1 and inside the 2× budget. The standalone fit of section 8 is
the check.

## 8. Verification and migration

### 8.1 What carries over

| Item | Carries over | Note |
| --- | --- | --- |
| `tests/goblindma/goblindma_engine_tb.sv` + `goblindma_hip_bfm.sv` (5 configurations, 7 phases) | unchanged | it drives `goblindma_top` through the HIP stream, BAR2 and the line port: the host contract. The model's F3 accounting stays valid because of the reservation rule chosen |
| its 18 mutations | re-planted | they name v1 internals; same faults, new places. Add: slot freed before drained, tag reused before its last completion, CQ out of descriptor order, prefetch past `SQ_TAIL` |
| `goblindma_ddr_lease_tb`, platform and control benches, libgoblindma tests | unchanged | adapter, register semantics and host library do not change |
| `tests/goblindma/goblindma_edge_tb.sv` | ports adapted | the edge's engine-side ports change (512-bit lines, slot in the read record) |
| `+perf` floors in `scripts/sim-goblindma-engine.sh` | replaced | see below |

### 8.2 New benches and thresholds (bytes per 200 MHz cycle, 256 KiB unless stated)

| Bench | Threshold | Model value |
| --- | --- | --- |
| C2H, MPS 128 / 256, latency 40 and 300, as written | ≥ 30.0 / 33.0 | 31.6 / 35.0 at 40; 30.8 / 34.1 at 300 |
| H2C, MPS 128 / 256, as written | ≥ 20.5 / 21.5 | 21.5–22.0 / 22.7–23.6 |
| H2C, `rx_gap_pct = 0`, latency 40 | ≥ 27.5 / 29.0 | 29.3 / 30.4 |
| H2C, `rx_gap_pct = 0`, latency 300 | ≥ 26.0 / 27.0 | 27.4 / 28.5 |
| 4 KiB × 64, latency 300: H2C as written, C2H | ≥ 20.0, ≥ 29.0 | 21.2, 30.5 |
| per-descriptor cost at latency 300 (4 KiB × 256 against 4 KiB × 64) | ≤ 8 cycles | 2–6 |
| stall counters | H2C "no tag" zero at latency 40 and 300 (`rx_gap_pct = 0`); edge "idle with a packet waiting" zero in C2H | 0 |
| DDR stall injection (38 cycles per page) | C2H unchanged within 1 %, H2C within 2 % | 0 %, 0–0.3 % |
| random backpressure on TX, RX and DDR with the data checks on | functional pass, no underrun, no overflow | — |

### 8.3 Build order, each block verified alone

1. **Model as the oracle.** Keep `tools/goblindma_model` in step with each block;
   a bench result more than 5 % from the model is a bug in one of them.
2. **Edge TX former, continuous, 512-bit line FIFO.** Edge bench with the
   model's TX rules; back-to-back and store-and-forward mutations. As a
   first card step it can ship behind v1's engine through a row-to-line
   shim: model 4.27 GB/s C2H at MPS 128 (from 3.56), 5.00 at MPS 256.
3. **Reorder RAM banks and the slot field in the tag table.** Edge bench:
   every row against host memory, slot aliasing mutation.
4. **Tag and slot pool, admission, two-stage event check, timeouts, kills.**
   Unit bench with a scripted event stream; F3, F4, F7 mutations.
5. **H2C drain, DDR writer, retire.** Unit bench against the DDR model.
6. **C2H reader, staging, packetiser.** Unit bench; error mid-packet.
7. **Descriptor prefetch and CQ reservation.** Ring wrap, CQ full, invalid
   descriptor behind valid ones, error with younger descriptors in flight.
8. **System bench and perf benches** (8.1, 8.2), then the perf block.
9. **Standalone fit, three seeds** (`GOBLINDMA_FIT_TOP=core`), then the platform
   fit with the CDC check. Card loads are a separate, reviewed step.

### 8.4 On the card

| Step | Sweep | Prediction to confirm | Counters |
| --- | --- | --- | --- |
| 1 | v1 with the perf block only (optional, cheap) | H2C DDR-not-ready ≈ 38 cycles per page; lookups = pages | 8, 22 |
| 2 | 16 MiB, descriptor 4 KiB to 16 MiB, both directions | C2H (card figure omitted) flat; H2C 6.4 (128 B completions) or 5.33 (64 B); per-descriptor cost < 0.05 µs | 1, 2, 16–18 |
| 3 | read latency | mean ≈ 160 engine cycles (0.8 µs); maximum well under the 50 ms timeout | 19–21 |
| 4 | stall attribution at full rate | H2C: "no completion space" small at 0.8 µs; C2H: "line FIFO full" dominant, `tx_st_ready` low small | 3–15 |
| 5 | MPS 256 (`pci=pcie_bus_perf`), MRRS 256 and 512 | C2H ~7.0; H2C per completion size; MRRS 256 no worse while latency < 1 µs | all |
| 6 | both directions at once | sum bounded by DDR (UNKNOWN, measure) | 8, 10 |
| 7 | error drills (UR, timeout, DDR error, engine reset) as in v1's plan | contract unchanged | STATUS, ERROR |

## 9. Open questions

1. **H2C status 4 with younger descriptors in flight.** Accept that a late
   DDR write error may leave younger descriptors' card pages partly written
   (no CQ entry is posted for them), or hold each descriptor's first line
   until its predecessor is fully acknowledged (strict; costs the DDR
   acknowledge latency per descriptor, about 0.1 µs in the bench).
2. **MRRS when MPS goes to 256.** Raise MRRS to 512 on our endpoint, or run
   at 256 and, if the measured latency is above about 1 µs, ask the HIP for
   64 tags.
3. **Perf bench.** Add a `rx_gap_pct = 0` perf mode beside the existing one
   (a test change; this task could not make it), or redefine the H2C target
   against the bench ceiling.
4. **First card step.** The continuous edge former alone behind v1's engine
   (small, confirms the model at 4.27 GB/s), or v2 in one step.
5. **HIP regeneration items**, each UNVERIFIED on this HIP variant: a larger
   RX buffer preset (moves the latency knee), 64 tags, multiple packets per
   cycle. None is needed for the predictions above.

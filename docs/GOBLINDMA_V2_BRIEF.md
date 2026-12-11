# GoblinDMA v2: design brief (revision 2)

**Superseded 2026-11-18** by the [GoblinDMA plan (v1.5 + 2.5)](GOBLINDMA_PLAN.md). No v2 RTL was written. Kept as a record.

Status (2026-11-15): brief, for review by the user before it goes to Fable.
It revises the 2026-11-14 v2 design ([GOBLINDMA_V2_DESIGN](GOBLINDMA_V2_DESIGN.md))
against everything learned since: the v1.5 lifecycle work, the adversarial
review, the timing audit and design rules, and the 0CzORQ card measurements.

## 1. The task

Produce a complete, reviewable design for GoblinDMA v2 and the cycle model
that predicts it. **Design and model only: no RTL, no Quartus build, no
hardware access.** RTL starts after the user has reviewed the design.

Deliverables:

1. `docs/GOBLINDMA_V2_DESIGN_REV2.md`: the design (structure below). The
   2026-11-14 design stays as it is, as the record of the first pass.
2. `tools/goblindma_model/` updated for v2 rev 2, still reproducing v1 (gate
   below). Its run output in `build/goblindma-v2-rev2/model-run.txt`.
3. `build/goblindma-v2-rev2/PROGRESS.md` at milestones, and a short final
   summary: what was decided, what is predicted, what stays open.

## 2. Good direction, bad direction

Use these as the standard for how this design is made.

**Bad: v1 → v1.5. Build first, find the limits on the card.**

- The datapath was written without a cycle budget. Each ceiling was found
  only after a card run: C2H staging took 4 cycles per 64 B line, the H2C
  reorder release asked for one row, waited for the grant, then asked again.
  Each was fixed alone ((card figure omitted)), then the datapath was
  frozen while lifecycle fixes went on top.
- Two costs were never designed out or explained: about 1.9 µs per H2C
  descriptor (fetch → data → CQ run one after another) and a DDR-side stall
  the model puts at 38 cycles per 4 KiB page.
- Robustness was added after the fact. The review found four critical
  lifecycle defects (unacknowledged channel/engine reset, unvalidated CQ
  entries, ignored unmap failure) in a datapath already on the card.
- Timing was closed build by build (seed sweeps, then structural fixes), and
  the engine bench never ran with the real DDR lease adapter until late.

**Good: the v2 first pass. Model first, numbers before RTL.**

- A cycle model reproduced v1 in simulation (28 configurations, worst 2.7 %)
  and on the card (about 2 % after one stated calibration) before anything
  new was proposed.
- Ceilings came from arithmetic (Avalon-ST 256: 6.40 GB/s at MPS 128). The
  model showed the perf bench itself caps H2C at (card figure omitted).
- The architecture was chosen from the model, with alternatives rejected by
  number, and a verification plan with thresholds taken from it.

Rev 2 keeps the good process and adds what the bad one taught: lifecycle,
identity and timing structure are designed in from the start, not added.

## 3. The 2026-11-14 design against what we learned

Each row is a required change for rev 2.

| v2 (2026-11-14) | Learned since | Rev 2 must |
| --- | --- | --- |
| §4.7 "Engine reset: as v1" | v1's reset was review finding C1/C2: engine reset dropped the quarantine while old traffic survived; channel reset reported success while a descriptor still ran. v1.5 fixed it ([GOBLINDMA_CTRL](GOBLINDMA_CTRL.md#v15-register-and-reset-contract-2026-11-15)) | Take the v1.5 reset contract as given: request → abort/drain from any state → acknowledgement with generation counters; quarantine survives engine reset; clears only after a transport reset. Design the reset path through every new stage (prefetch FIFO, slots, line FIFOs, staging, both crossings) and say what each holds at the acknowledgement |
| §9 open question 1 (H2C status 4 with younger descriptors in flight) | Decided (v1.5, review I6): partial younger writes are accepted only inside a defined queue-fault boundary | Define the queue-fault record: last retired and failed sequence, the invalidated suffix; the host fails that suffix exactly once. No strict per-descriptor hold |
| §4.6 prefetch | v1.5 Phase C specifies separate fetch, issue and retire cursors and CQ space reserved before fetch | Keep §4.6 and make the three cursors and the fault record explicit |
| No second descriptor input | Decided (v1.5): a card-side sequencer also produces DMA work. Review contract: host grants authority; descriptors carry `{source, context, epoch, job, sequence}` from acceptance to retirement; host SQ entries alone move SQ head; sequencer work completes to its own sink; credits reserved before acceptance; fair arbitration at packet boundaries; one reset covers both producers | Design the second input into v2 from the start (v1.5 Phase C is absorbed into v2, see §6). The sequencer itself is out of scope; its interface is in |
| §4.8 counters at BAR2 0x040/0x044 | v1.5 uses 0x038–0x068 (FEATURES, RESET_STATUS, DDR counters, ECC registers) | Additive registers from 0x06c up, or a new window; FEATURES bits and VERSION as the library's capability check (B7). The ECC and DDR registers stay where they are |
| §7 timing table | Design rules 1–6 ([DESIGN_RULES](DESIGN_RULES.md)) from the timing audit | Show for each new structure how it meets rules 1–5: registered Intel IP ports (HIP and the line port), registered M20K outputs, no same-cycle decide-and-load of 512-bit registers, duplicated address registers for wide tables, every crossing through our primitives with a named constraint |
| §8.3 step 9 "Standalone fit, three seeds" | No seed sweeps (DESIGN_RULES) | One standalone fit, then the platform build; the timing audit must report zero warnings |
| §8.1 benches | The engine bench ran without the real lease adapter until late; a sim tie-off (`recovery_quiesced`) differed from hardware and hid a bug; the reset trial found a C2H drain defect | Every perf and error test also runs in the real-DDR system bench (`GOBLINDMA_TB_REAL_DDR`); sim tie-offs as in hardware; a 60-round reset-trial equivalent in simulation; review probes as regression tests; Icarus and Verilator |
| §9 open question 3 (bench RX idles 25 %) | Still open | Add an `rx_gap_pct = 0` perf mode beside the existing one and set H2C targets against it |
| Calibration A (38 cycles per page, mechanism UNKNOWN) | Split by direction on 0CzORQ (2026-11-16, CONFIRMED counters, evidence `20261116-goblindma-0CzORQ-ddr-stall-split`): large descriptors, H2C 27.1 stall cycles per 4 KiB page (19.9 at the fast path, 7.1 in the lease adapter), C2H 22.4 ((card figure omitted)); 9.5 % of active cycles. H2C runs at 285 cycles per page against the uncalibrated model's 256, so the measured stall explains about 89 % of the gap (INFERRED); A overestimates. The adapter part is about one lease round trip per page; the fast-path cause is not yet separated | Recalibrate A from these numbers. Per-direction, per-reason stall counters (§4.8 list plus a waitrequest burst-length histogram) in v2; the design must stay within 2 % of target with the measured stall. Prefetching the next page's lease is a candidate (about 7 cycles per page) |
| Targets set on 16 MiB descriptors | The kernel driver will issue one descriptor per 4 KiB page (v1.5 decision); the encoder runs both directions at once | Make **4 KiB descriptors, both directions concurrently**, the primary target. Large descriptors and one direction are secondary |

## 4. Facts to design against

All CONFIRMED on our card unless labelled.

- Gen3 x8 on HIP X0 (X0_Y12), Avalon-ST 256-bit at 250 MHz coreclkout.
  This host: MPS 128, MRRS 512 set by us. Host completion size and read
  latency are UNKNOWN (model calibration B infers 0.8 µs).
- HIP completion buffer (Low preset): 773 × 16 B data, 195 headers; 32 tags.
- DDR: UniPHY, 512 bits at 200 MHz AFI ((card figure omitted)), reached through
  `goblindma_ddr_lease` → `ddr_line_fast_path` with page admission from
  `ddr_multi_client_memory_service`. The DMA shares the EMIF with other
  clients.
- 0CzORQ (current image): ALMs 19,566 / 172,600 (11 %), RAM blocks 326 / 2,014
  (16 %). Timing: setup +0.275 ns, hold +0.029, recovery
  +0.699, removal +0.077. Area is not a constraint; the 250 MHz edge next to
  the HIP is.
- Measured 0CzORQ throughput, MB/s H2C / C2H, one direction at a time:
  4 KiB descriptors 1,222 / 1,956; ≥ 256 KiB 2,850 / 3,496.
- **DDR stall by direction** (2026-11-16, 12 runs, evidence
  `<archive>`,
  `split.txt` and `split-summary.txt`). Counters, median of 3, cycles per
  4 KiB page (one lease lookup per page per direction):

  | Descriptor | Dir | Stall at the line port | at the fast path | in the adapter | Active cycles per line |
  | --- | --- | --- | --- | --- | --- |
  | ≥ 1 MiB | H2C | 27.1 | 19.9 | 7.1 | 4.45 |
  | ≥ 1 MiB | C2H | 22.4 | 16.0 | 6.3 | 3.61 |
  | 64 KiB | H2C / C2H | 26.3 / 21.2 | 19.1 / 12.9 | 7.2 / 8.4 | 4.64 / 3.44 |
  | 4 KiB | H2C / C2H | 28.8 / 17.3 | 23.9 / 11.4 | 4.9 / 5.9 | 7.81 / 3.89 |

  "Line port" is `ln_valid && !ln_ready` (BAR2 `DDR_STALL`); "fast path" is
  the adapter offering a line the fast path does not take (`FASTPATH_STALL`);
  "adapter" is the difference, which also absorbs propagated backpressure.
  Read with the RTL: `goblindma_ddr_lease.sv`, `ddr_line_fast_path.sv`,
  `ddr_emif_command_stage.sv`, and the counter wiring in
  `pcie1_inventory_top.sv`.
- **The DDR controller is readable source, not a black box.** The UniPHY
  HPC II controller generated for 0CzORQ is plain Verilog (no encryption):
  `build/ddr3-bist.SaBxbn/generated/synthesis/submodules/alt_mem_ddrx_*.v`
  (35 files; the PHY is the part that is not). Its parameters there include
  `MEM_TREFI=6240` and `MEM_TRFC=208` (memory clocks at 800 MHz: 7.8 µs and
  260 ns), `MEM_TRCD=11`, `MEM_TRP=11`, `MEM_TWTR=6`, `AFI_RATE_RATIO=4`,
  `CTL_CMD_QUEUE_DEPTH=8`, `CTL_LOOK_AHEAD_DEPTH=4`, `CTL_TBP_NUM=4`,
  `MAX_PENDING_RD_CMD=32`, `CFG_REORDER_DATA=false`, `ENABLE_BURST_MERGE=false`,
  `CTL_ECC_ENABLED=true`, `CFG_STARVE_LIMIT=10`. Read it in place; it is
  Intel's generated output and is not copied into the repository. That
  directory is kept by the pruner because 0CzORQ's project references it.
  Arithmetic only (INFERRED): refresh blocks about 52 AFI cycles every 1,560,
  which is about 9.5 cycles per H2C page and 7.7 per C2H page if fully
  exposed, roughly half the fast-path stall.
- Need (from [GOBLINDMA_SPEC](GOBLINDMA_SPEC.md)): 4K60 4:2:0 frames are
  (card figure omitted) at 8 bit, (card figure omitted) in 16-bit storage; bitstream far smaller. The
  spec target is ≥ 3 GB/s per direction. v1.5 already exceeds the 8-bit need
  at 4 KiB; the 16-bit case and concurrent traffic are where it falls short.

## 5. What the design document must contain

1. The model reproduction gate, re-run on the current RTL (v1.5) and the
   0CzORQ card numbers above, including the 4 KiB rows. Same gate: 5 % in
   simulation, 10 % on the card uncalibrated, every calibration stated.
2. Bounds (keep §3 of the first pass, updated).
3. Architecture, with the rows of §3 above resolved. A table of every
   handshake and queue: who decides, from which registered signals, at which
   clock.
4. Lifecycle: reset, quarantine, fault boundary, both descriptor producers,
   for every stage. A state table of what each buffer holds at each reset
   acknowledgement.
5. Cycle budget, buffers, crossings and their constraints (keep the first
   pass's tables).
6. Timing plan per design rules 1–5, path by path, with the 250 MHz edge
   treated as the risk.
7. Predictions: 4 KiB both directions concurrently (primary), then single
   direction and large descriptors, at host completion sizes 64 B and MPS,
   latency (card figure omitted) µs, with and without the measured DDR stall.
8. Verification: benches, thresholds from the model, mutations (the first
   pass's list plus lifecycle and identity mutations), the real-DDR system
   bench for every test.
9. Build order where each step is verified alone and the model is the
   oracle; the first card step chosen by the model (edge former behind
   v1.5's engine, or v2 whole) with the reason.
10. Card validation plan with predicted counter values.
11. **The DDR stall explained.** From the controller source and the numbers
    above, account for the fast-path stall per page and per direction:
    refresh (including the precharge-all before it), row changes with this
    address order and page placement, command-queue and look-ahead limits,
    read/write turnaround, ECC, our command stage's registered waitrequest,
    and the memory service's priority port. State which mechanisms fit the
    table, which are ruled out, and what remains. Then say whether it is worth
    building a controller-in-the-loop simulation (the plain-Verilog controller
    with an AFI-level DRAM timing model, in Icarus or Verilator; no Questa),
    and which card counters (step 2) would confirm the answer. Give the lease
    adapter part the same treatment (one lookup per page; would prefetching
    the next page's lease remove it).
12. Open questions, each with the measurement or decision that closes it.

## 6. Decisions made for this brief

- v2 absorbs v1.5 Phase C (prefetch with cursors, second descriptor input
  with identity). v1.5 Phases D (host lifecycle) and E (card validation) stay
  and apply to v2.
- The host contract (SQ/CQ rings, 32 B descriptors, 16 B CQ entries, BAR2
  control semantics, libgoblindma) is kept. Additions are additive and
  capability-gated.
- The DDR lease adapter and line fast path are kept as the one page
  authority. A design change to them is allowed only if the model shows it is
  the limit, and must be argued separately.
- The HIP configuration is kept. Regeneration options (RX buffer preset,
  64 tags, multiple packets per cycle) may be evaluated in the model and
  listed, not assumed.

## 7. Limits

- AGENTS.md is binding. No hardware access of any kind, no card loads, no
  Quartus builds, no programming, no I2C. No commits.
- Read before designing: this brief, [GOBLINDMA_V2_DESIGN](GOBLINDMA_V2_DESIGN.md),
  [GOBLINDMA_SPEC](GOBLINDMA_SPEC.md), [GOBLINDMA_ENGINE](GOBLINDMA_ENGINE.md),
  [GOBLINDMA_EDGE](GOBLINDMA_EDGE.md), [GOBLINDMA_CTRL](GOBLINDMA_CTRL.md),
  [GOBLINDMA_V1_5_PLAN](GOBLINDMA_V1_5_PLAN.md),
  [GOBLINDMA_REVIEW_2026-11-15](GOBLINDMA_REVIEW_2026-11-15.md),
  [DESIGN_RULES](DESIGN_RULES.md), [TIMING_AUDIT](TIMING_AUDIT.md),
  [DDR_LINE_FABRIC](DDR_LINE_FABRIC.md), and the RTL under
  `hardware/goblindma/rtl/` and `tests/goblindma/`.
- Use `graphify query` before searching the code (AGENTS.md).
- Label every claim CONFIRMED, INFERRED, UNVERIFIED or UNKNOWN. Model numbers
  are INFERRED.
- Make design decisions; don't stop at open questions. Record each decision
  with its reason and the alternative rejected.

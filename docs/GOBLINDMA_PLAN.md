# GoblinDMA plan: v1.5 + 2.5

Status (updated 2026-11-19): **the single plan for the shipped GoblinDMA IP**, by user
decision. It joins the v1.5 robustness plan and the 2.5 scheduling proposal.
GoblinDMA v2 ([first pass](GOBLINDMA_V2_DESIGN.md), [brief](GOBLINDMA_V2_BRIEF.md),
[rev 2](GOBLINDMA_V2_DESIGN_REV2.md)) is **superseded**: no v2 RTL was ever
written and nothing from it was fitted or run. Rev 2 stays as reference for its
DDR findings (refresh/DQS stall, turnarounds, bank map).

Why 2.5 and not v2: the duplex collapse and the 4 KiB stalls trace to DDR
direction turnarounds and descriptor/lease fetch, not to the datapath width.
2.5 fixes those in the existing engine; v2 rebuilt the datapath around them.

GoblinDMA should stay application-agnostic so it can be reused beyond the AV1
encoder.

## Where it stands

| Part | State | Evidence |
|---|---|---|
| v1.5 Phase A: rename, independent review | Done 2026-11-15 | [Review](GOBLINDMA_REVIEW_2026-11-15.md) |
| v1.5 Phase B: lifecycle and trust | Done; on the card in `0CzORQ` | [STATUS](../VALIDATION.md) |
| 2.5 steps 1-2: counters and line-port batching | Done; on the card in `1H2ej2` (2026-11-19). Duplex 1 MiB 2.29-2.35 / 2.31-2.38 GB/s with batch 4 (was about 1.0) | [CTRL](GOBLINDMA_CTRL.md#on-the-card-image-1h2ej2-2026-11-19-confirmed) |
| Phase C C1+C2: descriptor prefetch, H2C issue/CQ overlap | Done; on the card in `6LxBKR` (2026-11-19). All four Phase C targets met (table below) | [Phase C §11](GOBLINDMA_PHASE_C_DESIGN.md#11-implementation-progress) |
| Phase C C3: second descriptor input (grants, sink, BAR2 test producer) | Done; on the card in `XZQhSD` (c3d, 2026-11-19). `--seq-live` passes; rates equal `6LxBKR`. Took four fits (`qVIWyc`, `VVWmHv`, `E1rJdO` failed, each fixed by structure) | [Phase C §11](GOBLINDMA_PHASE_C_DESIGN.md#11-implementation-progress) |
| Hardening and lean card validation | Hardening done (page pool, crash reattach on the card, `t_prog` coverage closed). Lean validation done on `XZQhSD`; platform event MSI on the card in `gTaqFC` (2026-11-20). Lean validation: rates, kill/reattach, the reset trial, the tool-only fault tests, and the 2-hour soak (2026-11-20: 202 M descriptors, 3.29 TB each way byte-checked, 42 M sequencer ops, ECC/AER/dmesg unchanged) | below |
| 2.5 steps 3-4, FLR, full fault injection, lease lookahead | **Parked** in [GoblinDMA v3](GOBLINDMA_V3.md) | |
| 2.5 step 6 (DDR scheduler, QoS) | Moved to AV1 platform integration | below |

Measured on the card (CONFIRMED, 16 MiB transfers, MB/s H2C / C2H):

| Image | 4 KiB descriptors | 1 MiB | Duplex 4 KiB (batch 4/8) | Duplex 1 MiB |
|---|---|---|---|---|
| `0CzORQ` (v1.5) | 1222 / 1956 | 2850 / 3496 | — | 740-1100 each |
| `1H2ej2` (2.5 steps 1-2) | 1222 / 1956 | 2825-2854 / 3460-3468 | 1144-1201 / 1653-1726 | 2290-2350 / 2310-2380 |
| `6LxBKR` (Phase C C1+C2) | **2830-2836 / 3083-3094** | 2839-2866 / 3473-3525 | **2276 / 2092-2113** | not measured |
| `XZQhSD` (C3) | 2850-2861 / 3102-3121 | 2857-2877 / 3524-3542 | 2287-2305 / 2127-2131 | not measured |

Phase C targets (design note §2) against `6LxBKR`: H2C 4 KiB ≥ 2.3 (2.83),
C2H ≥ 2.8 (3.09), duplex 4 KiB ≥ 1.8 each way (2.28 / 2.09), large no worse
(unchanged). All met. The 2.5 model's 4.1-4.7 GB/s each way in duplex needs steps 3-4,
now parked in v3 (INFERRED, unmeasured).

## Decisions so far

| Date | Decision | Where |
|---|---|---|
| 2026-11-18 | One plan (v1.5 + 2.5); v2 superseded | this page |
| 2026-11-19 | 2.5 steps 1 and 2 in one build and one card load | `1H2ej2` |
| 2026-11-19 | Library default line policy: batch 4 / idle 8 on 2.5 images | `libgoblindma`, commit 68c0a5a |
| 2026-11-19 | Descriptor prefetch on by default (both channels); `--no-prefetch` for A/B | `libgoblindma`, commit 8ac2e66 |
| 2026-11-19 | Phase C: no lease lookahead (moved to step 6); BAR2 test producer, off by default; 8 queued descriptors and 4 grants per channel; §2 targets are the acceptance numbers | [Phase C §10](GOBLINDMA_PHASE_C_DESIGN.md#10-decisions-user-2026-11-19-go-with-your-recommendations-on-all-four) |
| 2026-11-19 | Sequencer input enabled per channel only with a valid grant; test producer selected by POLICY[20] | [CTRL](GOBLINDMA_CTRL.md) |
| 2026-11-19 | Lean close-out: 2.5 = current card features + C3 + hardening; steps 3-4 and the heavier lifecycle/fault work parked in v3; step 6 moves to AV1 platform integration | this page, [v3](GOBLINDMA_V3.md) |

## Order of work: lean close-out (user decision 2026-11-19)

The encoder needs about 0.19 GB/s of host DMA (1080p60 4:2:0 8-bit in, a
few MB/s of bitstream out); `6LxBKR` already does 2.1-2.3 GB/s each way in
duplex. So 2.5 finishes with what is on the card plus C3 and a short
hardening list. Throughput and lifecycle work beyond that is **parked, not
cancelled**, in [GoblinDMA v3](GOBLINDMA_V3.md), for when we want maximum
performance from the card. Each step is separately reviewable; every card
load needs its own approval.

1. ~~**Arbitration counters and line-port batching**~~ (2.5 steps 1-2):
   done, `1H2ej2`.
2. ~~**Phase C C1+C2**~~ (prefetch, H2C/CQ overlap): done, `6LxBKR`.
3. ~~**Phase C C3, second descriptor input**~~: done, `XZQhSD`
   (`--seq-live` on the card; session notes (not published: private log archive)).
4. **Hardening (in the C3 image or one more build):**
   - ~~the directed back-to-back event test for the `t_prog` forwarding~~:
     closed without a new test. Prefetch traffic in the suite catches a
     mutant without the forwarding, and the grant case is unreachable
     (Phase C design note §11);
   - ~~reattach after a crash~~: on the card in `XZQhSD`. SIGKILL during
     sequencer traffic, during the reset trial and during duplex, then a new
     session: each passed at full rate, AER clean;
   - the engine is proven idle (acknowledged engine reset) before bus
     mastering is enabled; this was already in `goblindma_start` (v1.5 Phase D);
   - ~~**per-session card pages**~~, which fixes the page leak (v1.5
     Phase D): done as a page pool, since the platform allocator cannot free.
     Later sessions reuse the pages earlier ones were granted; a reload
     discards the pool ([host library](GOBLINDMA_HOST.md)). On the card in
     `XZQhSD`: after the first run, every run reused all 4,096 pages.
     Known limit: pages are not cleared between sessions;
   - one open user at a time stays the rule until a kernel driver.
5. **Lean card validation** (replaces v1.5 Phase E; one campaign):
   - load, link and inspect; 4 KiB / 1 MiB one-direction and duplex rates
     against `6LxBKR`;
   - ~~a soak of about two hours: both directions and the sequencer at once,
     random sizes, byte-checked~~: passed on `XZQhSD` (2026-11-20, 7,200 s,
     no errors; session notes (not published: private log archive));
   - recovery: kill the process and reattach; the 60-round reset trial;
   - ~~fault tests the tool can do without config-space or bus actions: an
     unmapped host buffer in both directions, a card page the DMA does not
     own, a corrupted ring configuration, MSI masked~~: `--faults` passes on
     `XZQhSD` (2026-11-20, all nine checks and the interrupt counts;
     [host library](GOBLINDMA_HOST.md)).
6. ~~**Platform event interrupt**~~ (user decision 2026-11-20, in 2.5): done, `gTaqFC`. The platform event queue (BAR0 event records: DDR
   errors, page retirement, runtime faults) is poll-only in `XZQhSD`:
   `platform_health_event_pending` is unconnected in
   `pcie1_inventory_top.sv`. Route it to a spare GoblinDMA MSI vector (2 of
   the 4 are unused) behind a host-set enable bit, and give the library an
   eventfd for it like the channels'. The pattern worked on this card in the
   ABI 0.3 image ([control ABI](https://github.com/h4rm0n1c/x930613-board-reference/blob/main/docs/CONTROL_ABI.md#health-and-events)). Needs a
   fit and an approved image load; then a card test that raises a test event
   and counts one interrupt, and silence with the enable bit off.
   Source done 2026-11-20; fitted as `gTaqFC` (passes timing, worst setup +0.096 ns; CDC 22 PASS; 26,933 ALMs, +35) and **passed on the card 2026-11-20** (`--events`: one MSI per test event, none with the enable off, host interrupt counts match; channel MSIs alongside; rates, reset trial and fault tests unchanged; session notes (not published: private log archive)): `EVENT_MSI` at BAR2 0x06c
   (FEATURES[6]), the edge-triggered request in `goblindma_ctrl`, a toggle
   crossing into the edge and a pending bit in `goblindma_edge_tx` behind the
   channel vectors; `platform_health_event_pending` wired in
   `pcie1_inventory_top.sv`. System bench phase 15 passes; RTL mutants
   (level instead of edge, enable ignored, vector ignored, stale pending
   after MSI off) are each caught. Library `goblindma_event_irq`,
   `_event_fd`, `_events_drain`, `_event_test`; `goblindma-tool --events`.
7. **Release GoblinDMA 2.5** when 3-6 pass and every review finding is fixed
   with a test or documented as a known limit. Release figures are the
   measured ones (currently 2.8 / 3.1 GB/s at 4 KiB one direction, 2.3 /
   2.1 GB/s duplex), not the 2.5 model's.

Moved out of GoblinDMA:

- **2.5 step 6, the shared DDR scheduler and QoS,** becomes the first task of
  AV1 platform integration. It is the memory service's arbiter and is
  designed with the encoder's real memory clients, not a synthetic trace.
- **Encode job protocol** (Phase C design note §9) is designed with the
  encoder.

## Lessons from the Phase C fits (2026-11-19)

C3 needed four fits. Each failure was structural, not seed noise, and each
is now a rule in the `fpga-design-craft` skill:

- A wide register table copied through the word mirror cost 4k ALMs and
  timing (`qVIWyc`): grant storage moved to RAM.
- A 4 x 8-bit dual-clock RAM was left in registers by synthesis, an
  unsynchronised crossing (`VVWmHv`, −3.6 ns): small cross-clock state goes
  through the mirror.
- Synthesis folded the channel's `free_tag` register into the address
  register of a 32-entry tag-table RAM (`E1rJdO`, −0.50 ns): tiny tables are
  forced to logic.
- Any unregistered signal into the status mirror sits in front of its
  1,250-bit change compare (`E1rJdO`): mirror inputs are registered.
- Near-critical paths left from earlier builds (prefetch queue enable,
  BAR2 read mux) failed once the design grew; both now start at registers.

## Design gates from the Stratix V work

From the [review against the Stratix V findings](GOBLINDMA_V2_5_PROPOSAL.md#review-against-the-stratix-v-findings-coordinator-2026-11-18):

- **Timing:** the engine's `t_prog` table (+0.383 ns, 7 levels) and the
  memory service's `bad_map` RAM path (+0.385 ns, 34 columns) are at the
  limit at 200 MHz. New logic must not lengthen either. Pipeline `t_prog`;
  fix `bad_map` by distance.
- **Placement:** keep batching logic beside the DDR lease, next to the
  controller. Check every fitted image with the die map (`/die` on the status
  page; `scripts/die-map.py`).
- **Clocks:** PLL- or HIP-made global clocks only; no register-divided clocks.
- **Settings:** close timing by structure; no Quartus setting beats seed noise.
- Register every M20K output before decision logic.

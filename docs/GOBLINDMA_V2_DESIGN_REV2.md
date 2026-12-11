# GoblinDMA v2, revision 2: design, cycle model and the DDR stall

**Superseded 2026-11-18** by the [GoblinDMA plan (v1.5 + 2.5)](GOBLINDMA_PLAN.md). No v2 RTL was written. Kept as a record. Its DDR findings remain the reference for the shared DDR scheduler.

**Parked 2026-11-16:** the product target is 1080p60 8-bit, which v1.5 meets
with 4× headroom (AV1 BUDGET (unpublished research)). Kept as
reference, mainly for the DDR findings (refresh/DQS stall, turnarounds, bank
map), which feed the encoder's DDR scheduler.

Status (2026-11-16): design and model only. No v2 RTL exists, nothing here has
been fitted or run on the card. Written against
[GOBLINDMA_V2_BRIEF](GOBLINDMA_V2_BRIEF.md). The first pass
([GOBLINDMA_V2_DESIGN](GOBLINDMA_V2_DESIGN.md), 2026-11-14) stays as the
record; where the two differ, this document decides.

**Revised 2026-11-16 after card step A (both directions at once on 0CzORQ).**
Changed: section 0 (three rows), new section 7.6, step 1 in section 9, steps A
and C in section 10, section 12. Each change is marked "after step A". The v2
headline numbers did not change.

Labels: CONFIRMED (our card, our simulation of our RTL, or source read in
place), INFERRED, UNVERIFIED, UNKNOWN. Every model number is INFERRED. Numbers
from the controller-in-the-loop simulation are INFERRED too: they come from
Intel's generated controller RTL behind our RTL, without the PHY or the DRAM.

Evidence produced for this document:

| What | Where |
| --- | --- |
| Model | `tools/goblindma_model/` (`run.py`, `goblindma_model.py`, `goblindma_v2r2.py`) |
| Model output | `build/goblindma-v2-rev2/model-run.txt` |
| v1.5 simulation references | `build/goblindma-v2-rev2/ref/ref-v15-*.log` (Verilator `+perf`, unmodified bench and RTL) |
| Controller-in-the-loop bench | `build/goblindma-v2-rev2/trk-sim/` (`tb.sv`, `tb2.sv`, `cases.txt`, `ctl-results.txt`) |
| Progress notes | `build/goblindma-v2-rev2/PROGRESS.md` |

## 0. Result in brief

| Question | Answer | Label |
| --- | --- | --- |
| Does the model still reproduce v1 in simulation? | Yes. 28 first-pass configurations, worst 2.7 %; 16 configurations re-run on today's v1.5 RTL, worst 1.2 % (gate 5 %) | CONFIRMED against Verilator |
| Does it reproduce the 0CzORQ card numbers? | ≥ 1 MiB: C2H +1.4 %, H2C +12.5 % with no DDR stall (same 2.5-point miss as the first pass). With the DDR front end below, which has no parameter fitted to throughput: +1.7 % worst; all sizes including 4 KiB, 2.5 % worst. Its stall counters land within 1.3 cycles per page of the card's | CONFIRMED residuals |
| What is the DDR stall? | Refresh, and a DQS-tracking pass the UniPHY controller runs after **every** refresh. Together the controller serves nothing for about 130 of every 1,560 AFI cycles. This reproduces 91 % (H2C) and 98 % (C2H) of the fast-path stall. The adapter part is the page-lease lookup | CONFIRMED in the controller source; durations INFERRED (simulation) |
| What does the first pass miss? | Both directions at once. v1's line arbiter alternates H2C and C2H line by line, and each alternation costs a read/write turnaround in the DRAM. **After step A:** CONFIRMED on the card: (card figure omitted) at 4 KiB and (card figure omitted) at 1 MiB, against (card figure omitted) one direction at a time | CONFIRMED (card); mechanism INFERRED (simulation) |
| Chosen v2 | The first pass's 512-bit engine on the AFI clock, plus: DDR turns of 64 lines per direction, the next page's lease asked for ahead, prefetch with three cursors and a queue-fault record, a second descriptor input, the v1.5 reset contract through every stage | design |
| Primary prediction: 4 KiB descriptors, both directions at once | **5.4 / 5.4 GB/s** H2C / C2H with 128 B completions (5.1 / 5.4 with 64 B), flat from 0.4 to 1.6 µs host latency; 5.2 / 5.2 in the same-bank case; 4.6 / 6.1 at 2.4 µs. The DDR is the bound, not the link | model |
| Secondary | 4 KiB one direction: H2C 6.27 (128 B) or 5.24 (64 B), C2H 6.35. 1 MiB: 6.40 / 6.40 alone, 5.39 / 5.39 together | model |
| v1.5 today, same traffic (after step A) | Card: 4 KiB (card figure omitted) in both placements; 1 MiB (card figure omitted) other bank, 785–851 same bank. My prediction was (card figure omitted) and about 0.5 same bank. Two misses, section 7.6: at 4 KiB the two channels' descriptor cycles lock together (a regime the line-generator bench cannot show); the same-bank figure assumed the streams stay aligned, and they do not | CONFIRMED (card); explanation INFERRED (RTL bench) |
| Does the model reproduce the both-directions card runs? (after step A) | Partly. Against an RTL bench with the real v1.5 engine and Intel's controller: worst 3.6 %. Against the card: 4 KiB within 8.9 % with one stated calibration (host latency 0.67 µs instead of 0.80); 1 MiB other bank −6 % (−13 % with that calibration); **1 MiB same bank +18 to +23 %, not explained** | CONFIRMED residuals |
| Step-1 build (after step A) | Turn arbiter at the line port with **turn 4 lines, wait 8 cycles** (was 64 and 8). RTL bench: 4 KiB (card figure omitted), 1 MiB (card figure omitted), the same in both placements. 64 and 8 gives (card figure omitted) and (card figure omitted) | INFERRED (RTL bench with a simulation copy of the engine) |

## 1. The gate: v1 reproduced

Same gate as the first pass: 5 % in simulation, 10 % on the card, every
calibration stated. Run: `python3 tools/goblindma_model/run.py --gate`
(`GATE PASS`, exit 0).

### 1.1 Simulation

Verilator `+perf`, seed 7, bytes per 200 MHz cycle, 256 KiB × 1 and
4 KiB × 64.

| Reference | Configurations | Worst residual |
| --- | --- | --- |
| First pass: RTL before and after the 2026-11-14 mover fix | 28 | +2.7 % (H2C 4 KiB, MPS 128, MRRS 256, latency 40) |
| Today's RTL (v1.5), re-run 2026-11-16 for this document: MPS 128/256 × MRRS 256/512 × latency 40/300 × both directions | 16 | +1.2 % |

The v1.5 lifecycle work moved the simulated throughput by under 1 %
(CONFIRMED: for example H2C 256 KiB at MPS 128 / MRRS 512, 15.38 → 15.41), so
the v1 model needed no change.

### 1.2 Card (0CzORQ, one direction at a time, MPS 128 / MRRS 512)

Card values are the medians of three runs in
`20261116-goblindma-0CzORQ-ddr-stall-split/split.txt`. Stall and active
columns are cycles per 4 KiB page and per line.

| Descriptor | Dir | Card MB/s | Model, no DDR stall | Model, DDR front end | Line-port stall: card / model | Fast-path stall: card / model | Active per line: card / model |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 4 KiB | H2C | 1,230 | 1,235 (+0.4 %) | 1,214 (−1.3 %) | 28.8 / 23.2 | 23.9 / 18.0 | 7.81 / 7.55 |
| 4 KiB | C2H | 1,953 | 1,928 (−1.3 %) | 1,905 (−2.5 %) | 17.3 / 19.8 | 11.4 / 10.2 | 3.89 / 3.72 |
| 64 KiB | H2C | 2,632 | 2,911 (+10.6 %) | 2,677 (+1.7 %) | 26.3 / 25.5 | 19.1 / 16.8 | 4.64 / 4.59 |
| 64 KiB | C2H | 3,496 | 3,547 (+1.5 %) | 3,542 (+1.3 %) | 21.2 / 21.5 | 12.9 / 12.0 | 3.44 / 3.42 |
| 1 MiB | H2C | 2,845 | 3,200 (+12.5 %) | 2,893 (+1.7 %) | 27.0 / 27.2 | 19.9 / 18.6 | 4.46 / 4.42 |
| 1 MiB | C2H | 3,506 | 3,556 (+1.4 %) | 3,556 (+1.4 %) | 22.2 / 22.8 | 15.7 / 15.7 | 3.62 / 3.60 |
| 16 MiB | H2C | 2,860 | 3,200 (+11.9 %) | 2,893 (+1.2 %) | 27.1 / 27.2 | 19.9 / 18.6 | 4.45 / 4.42 |
| 16 MiB | C2H | 3,506 | 3,556 (+1.4 %) | 3,556 (+1.4 %) | 22.4 / 22.8 | 16.0 / 15.7 | 3.61 / 3.60 |

Holdout (not used anywhere): the pre-fix image at 16 MiB, card (card figure omitted)
model 2,486 (+1.5 %) / 3,200 (+1.0 %).

Without a DDR stall, H2C at ≥ 1 MiB misses the 10 % gate by 2.5 points, as in
the first pass. With the DDR front end the gate passes at 1.7 %.

### 1.3 Calibrations

- **B, host side, unchanged:** 200 HIP cycles (0.80 µs) from MRd to first
  completion, oldest read first, MPS-sized completions. INFERRED. It matters
  only below 1 MiB.
- **A′, card side, replaces A (38 cycles per page, one fitted number).** The
  model now contains the line port as the card presents it (`DdrCard`): the
  lease adapter's stage A and output stage, the fast path's check stage, the
  two-entry command stage and the controller. Its constants:

  | Constant | Value | Source |
  | --- | --- | --- |
  | Refresh period | 1,560 cycles | CONFIRMED controller parameter (`MEM_TREFI` 6240 ÷ 4) |
  | Controller blocked per refresh | 133 cycles | controller-in-the-loop simulation (128 to 135 at saturation) |
  | Commands the controller still takes while blocked | 5 | same (burst 113 with a line every 4 cycles) |
  | Bank change, direction change | 3, 4 cycles | same |
  | Same bank, other row, per direction change | 8 / 6 / 3 cycles for turns under 4 / under 16 / longer | same |
  | Stage-A hold at a page's first line | 11 cycles | admission path: answer 9 cycles after the question. The service's state machine gives 5 plus the bad-page-map probe; the card's adapter counters fit 8 to 10 (section 11.4). INFERRED |
  | Controller read latency | 8 cycles | UNKNOWN on the card. Chosen so v1's per-descriptor cost at 4 KiB C2H stays in the gate (22 gave −6.1 %). This is the one constant chosen from a card throughput row |

  `DdrCard` is checked against the controller-in-the-loop simulation in 14
  cases (one direction at v1 cadence and saturated, both directions with
  turns of 1 to 256 lines, other bank and same bank): worst residual 7.6 %,
  `DDR MODEL CHECK PASS` (section 1e of the model output).

## 2. Bounds

### 2.1 Per direction, GB/s (unchanged from the first pass)

| | MPS 128 | MPS 256 | Label |
| --- | --- | --- | --- |
| Gen3 x8 after 128b/130b | 7.877 | 7.877 | CONFIRMED arithmetic |
| Link, MWr | 6.50 | 7.06 | INFERRED (2 % DLLP/SKP assumed) |
| Link, CplD at MPS size / at 64 B | 6.68 / 5.88 | 7.16 / 5.88 | INFERRED; the host's completion size is UNKNOWN |
| Avalon-ST 256, MWr or MPS-sized CplD | 6.40 | 7.11 | CONFIRMED arithmetic |
| Avalon-ST 256, 64 B completions | 5.33 | 5.33 | CONFIRMED arithmetic |
| HIP completion buffer (12,368 B) ÷ round trip | 19 at 0.64 µs, 10 at 1.2 µs, 5.2 at 2.4 µs | same | CONFIRMED arithmetic |

### 2.2 New: the DDR, GB/s (controller-in-the-loop simulation, INFERRED)

| Traffic at the line port | Total | Note |
| --- | --- | --- |
| Arithmetic, 64 B per AFI cycle | 12.8 | CONFIRMED arithmetic |
| One direction, saturated, as built | 10.1 | lease lookup 9 cycles per page, refresh and tracking 8.5 %, bank change 3–4 cycles per 128 lines |
| One direction, lease answer in 1 cycle | 11.0 | the adapter alone still holds 3 cycles per page |
| Both directions, alternating lines, other bank / same bank | 2.4 / 1.0 | read/write turnaround at every line (v1's arbiter) |
| Both, turns of 8 / 32 / 64 / 256 lines, other bank | 7.1 / 9.3 / 9.9 / 9.9 | |
| Both, turns of 8 / 32 / 64 / 256 lines, same bank | 5.4 / 8.6 / 9.6 / 9.9 | |

So with both directions running, the DDR ((card figure omitted) per direction as
built, 5.4 with the lease asked for ahead) is below the Avalon-ST bound
(6.40). **The primary target is DDR-bound.** One direction alone is still
bound by Avalon-ST.

### 2.3 New: the shared TX stream

With both directions running, `tx_st` carries C2H data (5 beats per 128 B),
the H2C read requests (1 beat per 512 B) and both channels' CQ entries
(1 beat each). Per 4 KiB page pair that is 160 + 8 + 2 beats, so C2H is
capped at (card figure omitted) (CONFIRMED arithmetic; model (card figure omitted)).

### 2.4 The bench

Unchanged finding: `+perf` idles the RX driver 25 % of cycles, which caps H2C
at 4.57 (MPS 128) and 4.86 (MPS 256) GB/s for any design. Decided in section
8: a `rx_gap_pct = 0` mode beside the existing one; H2C targets are set
against it.

## 3. Architecture

### 3.1 Block diagram

```
             250 MHz coreclkout (thin edge)        |   200 MHz AFI (engine)
 HIP rx_st -> rx rank -> R0..R4 -> reorder RAM ----|--> in-order drain -> 16-line FIFO --+
            (register)     | tagtab  2 x 256b      |    512 b, 1 line/cycle              |      lease adapter       line fast path
                           | {rows,slot}           |                                     +--> (current + next page) -> + command stage -> EMIF
                           +-> event FIFO ---------|--> event check (2 stages)           |        ^ next-page hint
                                                   |      -> tags, slots, credit         |  DDR turn scheduler
 HIP tx_st <- tx rank <- continuous former <-------|-- read records <- read issue <------+  (64 lines per direction)
            (register)       ^        ^            |                      ^              |
                             |        +- headers --|-- packetiser <- 16-line staging <---+-- DDR reads (window 320 lines)
                             +- line FIFO 512 b ---|--------^
                                                   |   descriptor path, per channel:
                                                   |   host SQ -> fetch cursor -> 16-entry FIFO --+
                                                   |   sequencer input (ready/valid, identity) ---+-> issue cursor -> ... -> retire cursor -> CQ / sequencer sink
 BAR0/BAR2: the v1.5 register block (125 MHz), additive registers from 0x06c
```

### 3.2 Decisions

Each row: the decision, the reason, the alternative rejected.

| # | Decision | Reason | Rejected |
| --- | --- | --- | --- |
| D1 | Keep the first pass's datapath: 512-bit lines on the 200 MHz AFI clock, continuous TX former, 32 tags, 64 slots of 512 B, reservation returned at a request's last completion, two-stage event check | still the only option with headroom over the Avalon-ST bound and no engine logic at 250 MHz; the model's numbers for it are unchanged | first pass section 6, alternatives B and C |
| D2 | **DDR turn scheduler.** The line port serves one direction for up to 64 lines (one 4 KiB page). It changes direction when the turn is used up and the other direction waits, or when the owner has had nothing for 4 cycles and the other waits | alternating lines gives 1.17 / 1.17 GB/s, turns of 8 give 3.84, 16 give 4.60, 64 give 5.39 (model 4d). 64 lines is one page, so a turn ends where a lease ends | 256 lines: 5.07 / 6.06, more in total (+3 %) but unfair, and it needs four times the read window. Time-based turns: lines are what both sides buffer |
| D3 | **Ask for the next page's lease ahead.** The lease adapter gets a second positive cache entry per direction and a `next page` hint from the engine. Argued separately in section 3.6 as the brief requires | the lookup holds stage A about 9 cycles per page, in both directions. Model: 4.92 / 4.92 without it, 5.39 / 5.39 with it (+9.5 %) at the primary target | leaving the adapter as it is: the primary target then sits 9 % lower; a per-direction pipeline (two stage-A registers): larger change to the authority path for the same gain |
| D4 | **Keep the EMIF as generated.** Refresh and tracking cost 8.5 % of DDR time and are absorbed by buffers (section 5.2) | the 8.5 % does not bind one direction (6.4 of (card figure omitted)) | section 11.6 lists three ways to shrink it; each changes Intel's IP or the refresh policy and none is assumed |
| D5 | Prefetch with **three cursors** per channel (fetch, issue, retire) and CQ space reserved before fetch | brief; v1.5 Phase C | one cursor (first pass text) |
| D6 | **Queue-fault record** instead of a per-descriptor hold: on an error the channel records last retired sequence, failed sequence and the fetched suffix; the host fails that suffix once | decided in v1.5 (review I6) | strict hold of each descriptor until its predecessor is acknowledged: about 0.1 µs per descriptor for a case that never happens in normal operation |
| D7 | **Prefetch is a negotiated mode.** `FEATURES[6]` announces it; the host turns it on per channel with a new `CTRL` bit while the channel is disabled. Off, the channel runs one descriptor at a time with v1.5 semantics | the fault contract changes (younger descriptors may have run), so it cannot be a silent speed-up (I6); a v1.5 library keeps working | always on |
| D8 | **Second descriptor input** per channel: a ready/valid port carrying `{source, context, epoch, job, sequence}` plus the descriptor; its completions go to a sequencer sink, never to the host CQ | review contract; v1.5 Phase C | a shared CQ with a type field: changes the host CQ format for no gain while the sequencer does not exist |
| D9 | VERSION stays major 1: **1.6**. New registers from 0x06c and at channel +0x38/+0x3c. FEATURES bits 5 to 8 | the v1.5 library refuses another major version; everything here is additive | VERSION 2.0 |
| D10 | Tags stay at 32, the HIP stays as configured | 64 tags change nothing at the primary target (model 4d); the latency knee is the completion buffer, not tags | HIP regeneration (listed in section 12, not assumed) |
| D11 | C2H read window 320 lines; the TX line FIFO (512 lines) is the elastic buffer on that side | it must ride a 133-cycle DDR block plus the other direction's turn (section 5.2); 96 gives the same rate in the model, 320 is free in an M20K FIFO that is 512 deep anyway | a larger staging FIFO in MLABs |
| D12 | First card step: measure today's image with both directions at once, then a small v1.5 build with the sticky turn arbiter and the stall counters, then v2 whole (section 9) | the model's largest new claim is about traffic the card has never run; it costs no build to test | the first pass's "edge former behind v1's engine": it gains 20 % on C2H alone and nothing when both directions run |

### 3.3 Handshakes and queues

"Decides from" lists registered signals only. Every valid/ready below is a
FIFO push against reserved space or a registered ready (design rule 3).

| Interface | Kind | Who decides | From which registered signals | Clock |
| --- | --- | --- | --- | --- |
| HIP `rx_st` → rx rank | registered copy, `rx_st_ready` from a free count with margin 12 (as v1) | edge | event FIFO and reorder free counters | 250 |
| R4 → reorder RAM | write, no backpressure (space reserved at read issue) | engine, earlier | slot pool | 250 write |
| R4 → event FIFO | `async_fifo` push at eop | edge | FIFO full flag (cannot be full: one event per outstanding completion, sized for 195) | 250 → 200 |
| event check | 2-stage pipe, stalls one cycle on the same tag back to back | engine | tag table output registers | 200 |
| read issue → read-record FIFO | push; one per 2 cycles | engine | registered admission (`cplh`, `cpld`), free-tag FIFO head, free-slot FIFO head, record FIFO almost-full | 200 → 250 |
| descriptor fetch | the same read issue; fetch has priority when a channel's FIFO is at or below half | engine | descriptor FIFO count, `SQ_TAIL` mirror, CQ reservation counter | 200 |
| sequencer input → descriptor FIFO | ready/valid, offer held stable | engine: ready is a register (FIFO space and credits reserved) | descriptor FIFO count, sequencer sink credit | 200 |
| producer arbitration | round robin at descriptor boundaries, host first after reset | engine | the two valid registers, last-served bit | 200 |
| in-order drain → 16-line output FIFO | push against a reserved count | engine | order FIFO head, slot-done bit (registered), output FIFO count | 200 |
| DDR turn scheduler | owner register, turn counter, idle counter | engine | output FIFO not empty; C2H window counter; both registered | 200 |
| engine → lease adapter line port | valid/ready as today; `ln_ready` is the adapter's | adapter | stage A, output-stage count, read credit (existing) | 200 |
| engine → adapter next-page hint | valid plus page, no handshake (level until the page changes) | engine | issue cursor's next page register | 200 |
| adapter → memory service | existing admission question and answer, tagged by id | service | existing | 200 |
| DDR responses → 16-line staging | existing 256-entry response FIFO, credit counted | adapter / engine | read-out counter | 200 |
| staging → TX line FIFO | whole packets, push against reserved space | engine | staging count ≥ packet lines; line FIFO written count | 200 → 250 |
| packet headers, CQ entries → header FIFO | push after the packet's last line | engine | header FIFO almost-full | 200 → 250 |
| former: next packet | prepared-header stage, decided during the current packet | edge | header FIFO head register; line FIFO read-side written count minus lines granted; read-record head; `prefer_rd` toggle | 250 |
| tx rank → HIP `tx_st` | registered, readyLatency 3 (as v1) | edge | `tx_st_ready` pipeline | 250 |
| retire → CQ entry | in descriptor order per channel | engine | head descriptor's `lines left == 0` register | 200 |
| resets, doorbells, counters | `word_mirror_cdc` (as v1.5) | — | — | 125 ↔ 200 |

### 3.4 Descriptor path, prefetch and ordering

Per channel:

1. **Fetch cursor.** Reads entries between itself and `SQ_TAIL`, never across
   the ring wrap, up to 8 per MRd, one fetch outstanding. Before a fetch of n
   entries it reserves n CQ entries: `fetched − retired + n ≤ CQ free` (F14).
   Nothing speculative is read.
2. Descriptors are checked (spec section 4, with v1.5's 33-bit and 65-bit end
   checks) before they enter the FIFO. An invalid one travels as a marker and
   posts status 1 in its turn. Each entry gets a 16-bit **sequence**: the SQ
   index for host entries, the producer's own for sequencer entries.
3. **Issue cursor.** Takes descriptors in order, host and sequencer entries
   interleaved only at descriptor boundaries, and does not wait at a
   boundary. H2C: read requests; C2H: DDR reads.
4. **Retire cursor.** H2C: after DDR has acknowledged every line and the
   predecessor has retired. C2H: the CQ entry is the next word in the line
   FIFO after the descriptor's last packet. Host entries post a CQ entry and
   advance `SQ_HEAD`. Sequencer entries post `{identity, status, bytes}` to
   the sequencer sink and touch neither.
5. With prefetch off (D7) the fetch cursor waits for the retire cursor: one
   descriptor in the channel at a time.

### 3.5 Second descriptor input

One port per channel, 200 MHz:

```
sq_valid, sq_ready                      offer held stable until taken
sq_desc     {host_iova, card_addr, length, flags}     same fields and checks as a host descriptor
sq_id       {source[1:0], context[7:0], epoch[3:0], job[15:0], sequence[15:0]}
sk_valid, sk_ready                      completion sink
sk_data     {sq_id, status[3:0], bytes[31:0]}
grant_valid, grant_context, grant_epoch, grant_host_lo/hi, grant_card_lo/hi    written by the host over BAR2
```

- **Authority.** A sequencer descriptor is accepted only inside a grant the
  host wrote: its host range and card range must lie inside the grant's, and
  its context and epoch must match. Outside the grant it retires with
  status 1. The grant table (4 entries per channel in this design) is a BAR2
  window; its registers are part of the sequencer work, the check is here.
- **Identity** travels with the descriptor through the FIFO, the order FIFO
  (H2C) or read metadata (C2H) and the retire stage. Tags and slots do not
  carry it: they point at the order-FIFO entry, as host descriptors do.
- **Credits.** `sq_ready` is high only with a descriptor-FIFO entry and a
  sink entry reserved. A full sink stalls sequencer acceptance, never host
  work.
- **Reset** covers both producers (section 4.2). An offer not yet accepted
  is cancelled by `sq_ready` staying low; the sequencer sees the epoch
  change in the reset acknowledgement.
- The sequencer itself, its job protocol and the grant registers' layout are
  out of scope.

### 3.6 The lease adapter change (D3), argued separately

The brief allows a change to the lease adapter only if the model shows it is
the limit.

- **It is the limit for the primary target.** At saturation the lookup is the
  largest single loss on the DDR side: 9.0 of 17.2 stall cycles per page
  (controller simulation, section 11.4). The primary target is DDR-bound
  (section 2.2). Model: 4.92 → 5.39 GB/s per direction.
- **The change.** Today: one positive cache entry per direction; a miss
  holds stage A, and with it both directions, until the answer comes. New: a
  second entry per direction, `next`. The engine drives `next_page[dir]`
  (the page after the current one in the same descriptor, or the first page
  of the next prefetched descriptor). When stage A is not waiting for an
  answer, the adapter asks the memory service about `next_page` with the
  existing question/answer port and id. A positive answer fills `next` with
  page and generation. A line whose page equals `next` hits; `next` then
  becomes `current`.
- **What does not change.** Every page is still asked for, once, at the
  memory service. Only positive answers are cached, with their generation.
  The fast path still checks `lease_ok` and the generation against the
  current one for every line, so a lease prefetched before a retirement
  barrier is rejected exactly as a cached one is today. A negative or
  missing prefetch answer is dropped; the line then takes today's path.
  A flush clears both entries.
- **Cost.** One more 20 + 32-bit entry per direction, a compare, and one
  more reason to raise `adm_valid`. `hit_now` gets a third term; it stays a
  registered decision (`a_hit`), so rule 3 holds.
- **Verification.** `goblindma_ddr_lease_tb` with new cases: hint for a page
  the DMA does not own (must not open it), generation moves between the
  prefetch and the line (fast path rejects), hint changes while the question
  is out (answer discarded by id), flush with a prefetch outstanding. New
  mutations: negative prefetch answer cached; prefetched generation replaced
  by the current one; `next` not cleared on flush.
- **Where it sits in the build.** After v2 runs on the card without it
  (section 9, step 11), so its gain is measured alone: lease-adapter stall
  7 → about 0 cycles per page.

### 3.7 Registers (BAR2, additive)

`VERSION` = `0x0001_0006`. The DDR and ECC registers at 0x040 to 0x068 stay.

| Offset | Name | Contents |
| --- | --- | --- |
| 0x038 | `FEATURES` | adds [5] performance block, [6] prefetch with queue-fault record, [7] sequencer input, [8] lease prefetch. The library's capability check (B7): a v1.5 library needs bits 0..3 and ignores these |
| 0x010 | `CTRL` | adds [25:24] prefetch enable per channel (writable only while the channel is disabled; dropped and counted otherwise) |
| 0x06c | `PERF_INDEX` | RW, selects the counter read at 0x070 |
| 0x070 | `PERF_VALUE` | RO, 32-bit, free running in its own domain, one selected-word mirror |
| 0x074 | `PERF_SNAPSHOT` | W: latch all counters at once (so ratios are exact); RO: snapshot generation |
| ch + 0x38 | `QF_SEQ` | [15:0] last retired sequence, [31:16] failed sequence |
| ch + 0x3c | `QF_INFO` | [15:0] fetch cursor (end of the invalidated suffix), [19:16] status, [23:20] stage, [27:24] channel reset generation, [30] destinations partial, [31] valid |

Performance counters (index → counter):

| Index | Counter |
| --- | --- |
| 0 | engine cycles with a channel busy |
| 1, 2 | H2C lines written, C2H lines handed to the edge |
| 3–9 | H2C stall cycles, one reason per cycle, by priority: no descriptor, no tag, no slot, no completion space, head slot incomplete, DDR not ready, not its turn |
| 10–14 | C2H stall cycles: no descriptor, read window full, DDR not ready, not its turn, line FIFO full |
| 15–17 | edge TX: beats sent, idle with a packet waiting, `tx_st_ready` low |
| 18–20 | edge RX: beats, completions, completion bytes (the host's completion size) |
| 21–23 | read latency: samples, sum, maximum (issue to last completion) |
| 24, 25 | lease lookups, lease prefetches that hit |
| 26, 27 | fast-path stall cycles by direction (0x050 split) |
| 28 | cycles with a command at the EMIF and `waitrequest` high |
| 29–36 | `waitrequest` burst-length histogram: ≤ 2, ≤ 4, ≤ 8, ≤ 16, ≤ 32, ≤ 64, ≤ 160, > 160 cycles |
| 37 | longest `waitrequest` burst |
| 38, 39 | `afi_ctl_refresh_done` rises; cycles it is high (tracking time per refresh) |
| 40 | DDR direction changes |
| 41 | peak reorder slots in use |

## 4. Lifecycle

### 4.1 Contract taken as given

The v1.5 contract ([GOBLINDMA_CTRL](GOBLINDMA_CTRL.md#v15-register-and-reset-contract-2026-11-15))
holds unchanged: a reset is a request; the channel aborts and drains from any
state; the acknowledgement is the generation counter; the engine reset never
clears the quarantine; only a link-level reset does. Soft and hard faults keep
their meaning. v2 adds stages, so the drain has more to prove.

### 4.2 Reset path through every stage

On a channel reset request (and for both channels on an engine reset):

1. **Stop admissions.** Fetch cursor stops; `sq_ready` goes low; the issue
   cursor stops. The descriptor FIFO and the fetch in flight are marked
   aborted.
2. **Reads drain.** Every tag the channel owns (data and descriptor fetch)
   runs to its last completion or its timeout. Completions still write the
   reorder RAM; their slots are marked discard. A timeout or progress error
   quarantines the tag (F4) as today.
3. **H2C.** The in-order drain keeps walking the order FIFO but discards
   lines instead of pushing them. The 16-line output FIFO is emptied without
   offering lines. Lines already in the lease adapter or beyond complete
   there; the engine waits for their write reports.
4. **C2H.** No new DDR reads. Responses for reads already issued are taken
   and discarded (v1.5's C2H drain defect was a stranded offer: here the
   staging FIFO never holds a packet that has been offered to the edge and
   not pushed, because whole packets are pushed against reserved space).
   A packet whose lines are already in the TX line FIFO is finished: its
   header is pushed. A packet only partly pushed cannot exist.
5. **Edge.** The engine freezes its count of pushed posted packets; the
   generation increments only when the edge's sent count (mirrored to
   200 MHz) has reached it. This is v1.5's ordering guarantee, kept.
6. **Sequencer.** Accepted sequencer descriptors are retired to the sink
   with status "aborted" and their identity, exactly once each. The epoch in
   the acknowledgement tells the sequencer that older offers are void.
7. **Acknowledge.** Clear `SQ_HEAD`, `CQ_TAIL`, phase, `ERROR`, soft `FAULT`
   and the queue-fault record; increment the generation.

Bounds: step 2 by the 50 ms tag timeout, steps 3 and 4 by the 10 ms DDR
watchdog, step 5 by the 50 ms posted-write watchdog. A stage that cannot
drain is a hard fault and the reset is not acknowledged (v1.5).

**What each buffer holds at the acknowledgement:**

| Buffer | At a channel reset acknowledgement | At an engine reset acknowledgement | After a link-level reset |
| --- | --- | --- | --- |
| Descriptor FIFO, fetch in flight | empty; fetch tag returned or quarantined | empty, both channels | reset |
| Sequencer offer | not accepted (`sq_ready` low) | same | same |
| Tags | none owned by the channel except quarantined ones; the other channel's untouched | none live; quarantined tags stay quarantined and killed in the edge | all free, quarantine cleared |
| Completion reservation | returned for every drained tag; kept for quarantined tags (except after UR/CA) | same | reset to the HIP's values |
| Reorder slots | the channel's slots free; contents undefined, never read | all free | reset |
| Order FIFO, drain | empty of the channel's entries | empty | reset |
| H2C output FIFO | empty | empty | reset |
| Lease adapter | nothing of the channel in stage A, output stage or beyond; caches may stay (they are per direction and still valid) | drained through `ln_flush` (existing): no line, no response, no write report outstanding; caches cleared | reset with the AFI domain only; not by PCIe |
| DDR response FIFO, staging | no response of the channel outstanding | empty | n/a |
| TX line FIFO, header FIFO | nothing of the channel: all its packets are on `tx_st` | empty; edge idle; no MSI or kill pending | reset |
| Read-record FIFO | empty of the channel's records (they left before their completions could arrive) | empty | reset |
| Event FIFO | may hold events for quarantined tags only; they are dropped as stray | same | reset |
| Queue-fault record | cleared | cleared | cleared |
| Performance counters | keep counting | keep counting | reset |

### 4.3 Quarantine

As v1.5. A tag that timed out or broke progress order stays quarantined
until a link-level reset; its reorder slot is released, its reservation
kept. A read ended by UR or CA is finished and its tag returns. New in v2:
a tag is reusable when its last completion has arrived (first pass D), so
"reusable" and "quarantined" are decided in the same event-check stage, from
the same registered table read. A tag can be handed out again only by that
stage, never by the drain.

### 4.4 The queue-fault boundary

When descriptor f fails (statuses 2 to 5) with prefetch on:

1. The channel stops issuing. It posts **one** CQ entry, for f, in order,
   with its status and `sq_head` = f + 1.
2. It records `QF_SEQ` = {failed f, last retired r} and `QF_INFO` = {fetch
   cursor e, status, stage, generation, partial}. The invalidated suffix is
   (f, e): fetched, possibly partly executed, never completed.
3. No CQ entry is posted for the suffix. H2C lines of the suffix that were
   already at the line port may have been written (only for status 4, a DDR
   error reported after younger lines were offered; `partial` is set then).
   C2H: nothing of the suffix reaches host memory, because the failing
   descriptor's error is seen in order before staging.
4. The host reads the record (or infers it from the error entry), fails
   sequences f + 1 to e − 1 exactly once as "aborted, destination undefined",
   resets the channel and waits for the acknowledgement before it reuses
   their buffers or resubmits. Entries from e on were never fetched and are
   simply resubmitted.
5. Sequencer entries in the suffix retire to the sink as aborted with their
   identity.

A soft fault (bad doorbell or configuration) posts no CQ entry, as in v1.5;
the record is still written, and `FAULT` plus `QF_*` are readable even when
the rings are the thing that is wrong.

### 4.5 Two producers

| Aspect | Host SQ | Sequencer input |
| --- | --- | --- |
| Accepted when | fetched and checked; CQ entry reserved | `sq_valid && sq_ready`; FIFO entry and sink entry reserved; inside a grant |
| Sequence | SQ index | producer's `sequence` |
| Advances `SQ_HEAD` | yes | never |
| Completion | host CQ entry, MSI rules as v1.5 | sink word; the sequencer reports to the host in its own protocol |
| On a fault | queue-fault record; channel stops for both producers | aborted status in the sink with identity |
| On reset | failed by the host after the acknowledgement | retired as aborted before the acknowledgement |
| Fairness | round robin at descriptor boundaries; a producer cannot take two descriptors in a row while the other offers one | same |

## 5. Cycle budget, buffers, crossings

### 5.1 Cycle budget (engine cycles 5 ns, HIP cycles 4 ns)

| Stage | Per 64 B line | Per packet or read | Per descriptor | Capacity |
| --- | --- | --- | --- | --- |
| H2C read issue | — | 2 engine cycles per MRd | 0 | 256 B per cycle at MRRS 512 |
| RX edge, reorder write | 2 HIP beats | header beat shared | — | Avalon-ST bound |
| Event check | — | 1 engine cycle per completion | — | 200 M completions per second |
| In-order drain (RAM latency 3) | 1 | +1 when the head slot changes | 0 | 56.9 B per cycle |
| DDR turn scheduler | 0 | 0 | 0 | a direction change is free in the engine; the DRAM charges 4 cycles |
| Line port, lease adapter | 1 | — | first line of a page: +9 as built, 0 with the next-page lease | 64 B per cycle less section 11 |
| Controller | 1 | bank change 3 per 128 lines | — | blocked 133 of 1,560 cycles |
| C2H staging → packetiser → line FIFO | 1 | header in parallel | +1 CQ word | 64 B per cycle |
| Edge TX former | 2 HIP beats | +1 HIP beat header; +1 per MRd | +1 HIP beat CQ | 6.40 alone; 6.02 with H2C reads (section 2.3) |
| Descriptor prefetch | — | — | 1 MRd per ≤ 8 descriptors, 4 cycles check | — |
| Producer arbitration | — | — | 0 (decided while the previous descriptor issues) | — |

### 5.2 Buffers

Sized against a 133-cycle DDR block, a 64-line turn of the other direction
(about 70 cycles) and the lookup, back to back: about 210 engine cycles.

| Buffer | Size | Reasoning | Cost |
| --- | --- | --- | --- |
| Reorder RAM | 64 × 512 B = 32 KiB | in flight at 0.8 µs: 5.1 KiB. DDR outage: 210 cycles × 0.42 lines = 88 lines = 11 slots. The model fills all 64 at the primary target ("no slot" is how the DDR bound reaches read issue) and 128 slots give the same rate | 14 M20K |
| H2C output FIFO | 16 lines, MLAB | RAM latency 3 plus the adapter stage; 64 lines give the same rate | ~260 ALMs |
| C2H read window | 320 lines (response FIFO 256 + staging 16 + what the line FIFO holds) | the link drains 0.42 lines per engine cycle: 88 lines over an outage. 96 lines give the same rate | a counter |
| TX line FIFO | 512 lines | M20K minimum depth; holds the window | 13 M20K |
| C2H staging | 16 lines, MLAB | one MPS 256 packet plus pipeline; whole packets leave it | ~260 ALMs |
| Descriptor FIFO | 16 per channel, MLAB, 32 B + 6 B identity | (card figure omitted) × 1.2 µs ÷ 4 KiB = 2 ahead; prefetch batch 8 | small |
| Sequencer sink | 16 entries per channel | one per descriptor-FIFO entry | small |
| Lease cache | 2 entries per direction | section 3.6 | registers |

### 5.3 Crossings and constraints

As the first pass, with rule 5 made explicit: every crossing is one of our
primitives with a named constraint in `goblindma_edge.sdc` or
`goblindma_ctrl.sdc`, and the post-fit CDC check lists it.

| Crossing | Primitive | Width | Constraint |
| --- | --- | --- | --- |
| events 250 → 200 | `async_fifo` | 18 + slot | Gray pointers: `set_max_delay` and skew bound on the pointer bundle; first synchroniser stage cut by name |
| read records 200 → 250 | `async_fifo` | 80 | same |
| packet headers 200 → 250 | `async_fifo` | 75 | same |
| TX lines 200 → 250 | `async_fifo`, M20K, registered RAM output | 512 | same; data is read only after the pointer has crossed |
| reorder RAM 250 write → 200 read | dual-clock M20K, registered output | 2 × 256 | read only after the event has crossed (eop push) |
| kills, counters, cfg, credits, posted-sent count | `async_fifo` / `word_mirror_cdc` | — | bundled word: ±100 ns relax, 2 ns net delay, first stage cut |
| control and status 125 ↔ 200 | `word_mirror_cdc` (v1.5) | — | as v1.5 |
| performance counter read | one `word_mirror_cdc` for the selected word, one for the index | 32 + 8 | same |
| engine ↔ lease adapter ↔ fast path ↔ command stage | none: one AFI clock | 512 | — |

Each exception names exact registers and raises a critical warning if it
matches nothing. No clock-group cuts.

## 6. Timing plan

The 250 MHz edge next to the HIP is the risk ([TIMING_AUDIT](TIMING_AUDIT.md):
two paths under 1.0 ns in that domain, both HIP → edge through one level,
+0.687). The plan keeps the edge as thin
as v1's and puts everything new at 200 MHz.

### 6.1 By rule

| Rule | Where it applies in v2 | How it is met |
| --- | --- | --- |
| 1: registered Intel IP ports | HIP `rx_st`: a register rank with nothing in front (as v1). HIP `tx_st`: a register rank; the former's output feeds only that rank. Line port: the engine talks to the lease adapter, which reaches the EMIF only through `ddr_emif_command_stage` (unchanged). `afi_ctl_refresh_done` for the counters: sampled into a register first | review; audit `margin` on the HIP and EMIF groups |
| 2: registered M20K outputs | reorder banks, TX line FIFO, response FIFO, tag table and descriptor FIFO (MLAB, still registered before logic) | each RAM's output register on; the first-pass budget already counts RAM latency 3 |
| 3: no same-cycle decide-and-load of wide registers | 512-bit ranks: drain output, output FIFO, staging, line-to-beat register, lease stage A. Each loads from a registered one-bit enable computed the cycle before (space reserved, so the enable never depends on a compare in the same cycle). Turn changes switch a registered select | review |
| 4: duplicated address registers | reorder RAM: 14 M20K per side, so two read-address copies per bank and two write-address copies, `preserve`d. TX line FIFO: 13 M20K, two read-pointer copies | review; audit `margin` |
| 5: crossings through our primitives with named constraints | section 5.3 | audit `crossing` must be empty |
| 6: no debug JTAG masters | nothing added; counters go through BAR2 | review |

### 6.2 Path by path

| Path | Clock | Depth | Risk | Mitigation |
| --- | --- | --- | --- | --- |
| HIP `rx_st` → rx rank | 250 | 0 levels | **high by location, as today** | unchanged from v1 (+0.687 in the audit); nothing added to this rank |
| R0..R4 → reorder write address {slot, line} | 250 | tag table (MLAB, registered) → add → address register | medium | the slot comes from the tag table one stage earlier than v1 needs it; address registers duplicated (rule 4) |
| line FIFO RAM → line-to-beat 2:1 mux → tx rank | 250 | registered RAM output, 2:1 of 256 bits, 1 level | medium: 256 wide near the HIP | 2-entry skid after the FIFO so FIFO control is off the beat path; the select is a registered phase bit |
| header / read-record / CQ select into the tx rank | 250 | 3:1 of 256 bits | medium | the prepared-header stage holds the next packet's first beat ready; the select is registered at eop − 1 |
| next-packet decision | 250 | 1 level | medium | decided during the current packet from registered counts (written − granted ≥ lines), as v1's store-and-forward |
| `async_fifo` pointer compare → RAM read enable | 250 | v1's worst 250 MHz path | medium | read-ahead into the skid; compare registered |
| event → tag table → progress / done / quarantine / free | 200 | v1's worst 200 MHz path | high if single cycle | two stages (D1); same-tag back to back stalls one cycle |
| admission: 13-bit add and compare; tag and slot from free FIFOs | 200 | 4–5 levels | low | registered, one issue per 2 cycles |
| order FIFO head → slot done → reorder read address | 200 | 3–4 levels | medium | address registered (duplicated); the slot-change bubble pays for it |
| turn scheduler: two wants, turn and idle counters → owner | 200 | 3 levels | low | owner registered; line select follows one cycle later from the registered owner |
| engine → lease adapter stage A (512 bits) | 200 | 0 levels, long route across the die | medium | one register rank at each end (output FIFO head, stage A); latency is free |
| lease `hit_now` with the `next` entry | 200 | 20-bit and 32-bit compares → 1-bit `a_hit` | low | already a registered decision; data registers load on `load` alone |
| EMIF read data → response FIFO | 200 | +0.499 in the audit, 4 levels | medium, existing | unchanged; v2 adds nothing on it |
| descriptor checks (33-bit and 65-bit end checks, grant range compares) | 200 | 65-bit add and compare | medium | pipelined over the 4 check cycles the budget already has |
| stall-reason encode → counters; histogram | 200 | priority encode + 32-bit increment | low | reason registered first; increments are local |
| `PERF_VALUE` mux of 42 counters | 200 | 6 levels | low | selected word registered before the mirror; two-cycle read is fine |

### 6.3 Resources (estimates, INFERRED until fitted)

First-pass estimate: edge ~2.2k ALMs, engine ~4.5–5.3k, 29 M20K. Rev 2
adds: turn scheduler and second lease entry ~0.1k, identity and sink ~0.2k,
grant checks ~0.2k, counters and histogram 42 × 32 bits ~0.7k, queue-fault
record and cursors ~0.1k. Total about 8.0–8.8k ALMs with the register
block's 1.4k, 29 M20K. 0CzORQ uses 11 % of ALMs; area is not a constraint.

## 7. Predictions

`run.py` section 4. Steady state over 0.75 ms after 0.25 ms warm-up. Host:
oldest read first, no RX idle, completions of the stated size, 32
descriptors queued per channel. "No stall" is a DDR port that takes a line
every cycle; "card" is the DDR front end of section 1.3 with the two streams
in different banks; "same bank" is the worst placement. GB/s, H2C / C2H.

### 7.1 Primary: 4 KiB descriptors, both directions at once (MPS 128, MRRS 512)

| Completion size | Host latency | No stall | Card | Card, same bank |
| --- | --- | --- | --- | --- |
| 64 B | 0.4, 0.8, 1.6 µs | 5.13 / 6.06 | 5.14 / 5.41 | 5.15 / 5.19 |
| 64 B | 2.4 µs | 4.56 / 6.09 | 4.57 / 6.06 | 4.57 / 5.66 |
| 128 B | 0.4, 0.8, 1.6 µs | 6.15 / 6.00 | **5.39 / 5.39** | 5.17 / 5.17 |
| 128 B | 2.4 µs | 4.60 / 6.09 | 4.61 / 6.02 | 4.62 / 5.62 |

Reading: with the measured stall the DDR sets the rate and the scheduler
splits it evenly. With 64 B completions H2C is link-bound at 5.13 and C2H
takes the DDR time it leaves. At 2.4 µs the HIP completion buffer bounds H2C
at 4.6 (section 2.1) in every column. The rate does not depend on latency
between 0.4 and 1.6 µs.

**Within 2 % of target with the measured stall?** The brief asks the design
to stay within 2 % of target with the stall. For one direction it does (0 %,
section 7.2). For both directions the stall costs 12 % on H2C and 10 % on
C2H against the no-stall column, and no engine design can recover it: it is
DDR time (section 2.2). The target for the primary case is therefore set
from the DDR bound: **≥ (card figure omitted) per direction at 4 KiB, both directions**,
which the design meets with 7 % margin (3 % same bank). The spec's ≥ 3 GB/s
per direction and the 16-bit 4K60 need (1.5 GB/s) are met with wide margin.

### 7.2 4 KiB descriptors, one direction at a time

| Completion size | Host latency | H2C no stall | H2C card |
| --- | --- | --- | --- |
| 64 B | 0.4 to 1.6 µs | 5.24 | 5.24 |
| 64 B | 2.4 µs | 4.68 | 4.69 |
| 128 B | 0.4 to 1.6 µs | 6.27 | 6.27 |
| 128 B | 2.4 µs | 4.72 | 4.72 |

C2H alone: 6.35 with and without the stall. One direction uses 6.4 of the
DDR's (card figure omitted), so the stall is fully absorbed (0 % loss).

### 7.3 1 MiB descriptors

| Completion size | Host latency | Both, no stall | Both, card | H2C alone, card | C2H alone, card |
| --- | --- | --- | --- | --- | --- |
| 64 B | 0.8 µs | 5.33 / 6.13 | 5.28 / 5.28 | 5.33 | 6.40 |
| 64 B | 2.4 µs | 4.73 / 6.16 | 4.73 / 5.90 | 4.75 | 6.40 |
| 128 B | 0.8 µs | 6.40 / 6.08 | 5.39 / 5.39 | 6.40 | 6.40 |
| 128 B | 2.4 µs | 4.77 / 6.16 | 4.77 / 5.88 | 4.78 | 6.40 |

Per-descriptor cost: 4 KiB against 1 MiB is 6.27 against 6.40 (H2C) and 6.35
against 6.40 (C2H): 0.01 µs per descriptor (v1.5 on the card: 1.9 and about
1.0 µs).

### 7.4 Decisions by number (4 KiB, both directions, 128 B, 0.8 µs, card)

| Variant | Different bank | Same bank |
| --- | --- | --- |
| chosen: turn 64, next-page lease, 64 slots | 5.39 / 5.39 | 5.17 / 5.17 |
| DDR turn 1 (v1's arbiter) | 1.17 / 1.17 | 0.45 / 0.45 |
| DDR turn 8 | 3.84 / 3.84 | 2.58 / 2.58 |
| DDR turn 16 | 4.60 / 4.60 | 4.01 / 4.01 |
| DDR turn 256 | 5.07 / 6.06 | 4.89 / 6.07 |
| lease adapter unchanged | 4.92 / 4.92 | 4.73 / 4.73 |
| 128 slots; 64 tags; read window 96; output FIFO 64; MPS 256 | 5.39 / 5.39 each | 5.17 / 5.17 each |

MPS 256 changes nothing here because the DDR, not the link, is the bound.

### 7.5 Not modelled, so UNKNOWN on the card

`tx_st_ready` and flow-control backpressure; how fast host memory absorbs
writes; the host's completion size and ordering; IOMMU effects at these
rates; the other DDR clients' traffic through the memory service's priority
port; the real controller's behaviour with the PHY and DRAM attached (the
simulation returns zeros after an assumed read latency); the relative bank
placement of the two streams over a long transfer (it drifts when the rates
differ; the same-bank column is the floor).

### 7.6 After step A: v1.5 with both directions, and the step-1 build

Added 2026-11-16. Sources: card runs in
`20261116-goblindma-0CzORQ-duplex/duplex.txt`; `run.py` sections 1f and 1g;
the RTL bench `build/goblindma-v2-rev2/duplex-sim/` (`RESULTS.txt`).

**The RTL bench.** A build-area copy of the engine bench: the v1.5 RTL as in
the tree, the lease adapter, fast path and memory service, Intel's
controller and sequencer in place of the behavioural EMIF model, a root-port
model that serves the oldest read first with 128 B completions, and a
`+duplex` phase that does what `goblindma-tool --duplex` does. Nothing under
`tests/` or `hardware/` is edited. One direction at a time it gives 2,890 /
(card figure omitted) at 1 MiB and (card figure omitted) at 4 KiB with (card figure omitted) stall cycles
per page: within 1 to 5 % of the card ((card figure omitted) (card figure omitted) 27.1 /
22.4). INFERRED, like every simulation here.

**Address map, checked.** `CFG_ADDR_ORDER = 0` is chip, row, bank, column
(CONFIRMED, `alt_mem_ddrx_cmd_gen.v` line 246). For a 26-bit line address:
column = bits 6:0 (128 lines), bank = bits 9:7, row = bits 25:10. The first
run's `card_a = 0x21a71000` is line `0x869c40`: bank 0, row `0x21a7`,
column 64. "Other" (`+16 MiB + 32 KiB`) is bank 4, same column; "same"
(`+16 MiB`) is bank 0 on row `0x22a7`. The decode I assumed was right. The
misses are elsewhere.

**Miss 1: 4 KiB is 25 % below the prediction.** The prediction (0.97 / 1.09)
came from the line-generator bench, which offers lines at a steady rate. The
real engine runs one descriptor at a time: fetch, data, CQ. With two
channels doing that, there are two regimes (RTL bench, 4 KiB, MB/s H2C / C2H
and line-port stall per lease lookup):

| Host read latency, HIP cycles | 160 | 165–170 | 171 | 172–174 | 175 | 180 | 200 | 240 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| RTL bench | 664 / 680 (398) | 606 / 609 (455) | 793 / 874 (272) | 602 / 609 (455) | 837 / 943 (237) | 946 / 1,130 (167) | 952 / 1,212 (141) | 915 / 1,227 (124) |

- **Anti-phase** (latency ≥ 180): one channel moves lines while the other
  waits for the host. 42 % of lines follow a line of the other direction.
- **Locked** (latency ≤ about 174): both channels start their pages
  together, every line alternates, and both run at the same low rate.
- The card (742 / 823, stall 277, the same in both placements) sits in the
  narrow band between: the bench at 171 gives 793 / 874 with stall 272.
- With the latency spread evenly over 170 to 230 cycles per read, the bench
  stays anti-phase (947 / 1,183): the lock needs a steady latency.

So the 4 KiB both-directions rate of v1.5 is on a cliff: a 5 % change in host
latency moves it between 0.6 and (card figure omitted). Calibration B (200 cycles) put
the model on the fast side. **Calibration B2, stated:** for both-directions
rows the Python model uses 168 HIP cycles (0.67 µs; the bench's equivalent is
171), chosen on the 4 KiB rows. One-direction rows keep B = 200; they prefer
187 to 194. Why the card is at (card figure omitted) µs with both directions running
is UNKNOWN (open question 13).

**Miss 2: the same-bank penalty is milder.** I predicted about 0.5 GB/s for
the same bank. That is what the bench gives when every line pair really is
in one bank on two rows: (card figure omitted), 12.45 cycles per line. The card's 785 to
851 means 30 to 40 % of its lines were in that state, not all of them. The
streams do not stay aligned:

- H2C needs two host round trips before its first line (fetch, then data),
  C2H one. C2H therefore starts about 91 lines ahead (RTL bench), most of a
  128-line bank segment.
- At 4 KiB C2H is 11 % faster than H2C, so the two streams sweep through all
  bank offsets. Placement cannot matter, and on the card it does not (742 /
  823 against 740 / 824).
- At 1 MiB the bench's lead grows by about 107 lines at every descriptor
  boundary, which washes the placement out there too: 984 other, 1,015 same.
  **The card does not do that:** (card figure omitted) other, 785 to 851 same.

**Residuals, MB/s per direction (median of three card runs).**

| Case | Card | RTL bench, B | Model, B | Model, B2 |
| --- | --- | --- | --- | --- |
| 4 KiB, other bank | 742 / 823 | 951 / 1,212 | 936 / 1,202 (+26 / +46 %) | 800 / 895 (+7.8 / +8.7 %) |
| 4 KiB, same bank | 740 / 824 | 952 / 1,214 | 936 / 1,201 (+26 / +46 %) | 802 / 898 (+8.4 / +8.9 %) |
| 1 MiB, other bank | 1,039 | 984 (−5 %) | 975 (−6 %) | 902 (−13 %) |
| 1 MiB, same bank | 831 | 1,015 (+22 %) | 979 (+18 %) | 1,018 (+23 %) |
| Stall per lookup, 4 KiB | 277 | 141 | 146 | 263 |

The model follows the RTL bench to 3.6 % (gate 5 %: pass). Against the card,
the 4 KiB rows pass the 10 % gate with B2, the 1 MiB other-bank row passes
with B and fails with B2, and **the 1 MiB same-bank row fails either way**.
I did not add a parameter to force it. Two candidates remain, UNKNOWN which:
the lead does not grow on the card as it does with an ideal host, or a row
change costs more with the real PHY than the 12.45 cycles of the
simulation. Open question 12 gives the run that separates them.

**The step-1 build.** Open question 10 is closed: the line-generator
controller bench gives (card figure omitted) for turns of 64 with an 8-cycle wait
(queue model 1.92), and 1.23 / 1.96 at 4 KiB rates; the RTL bench gives 1.93 /
1.94 at 1 MiB. But the RTL bench also shows that 64 is the wrong turn for
v1.5's engine, which offers an H2C line only every fourth cycle:

| Turn, wait | 4 KiB | 1 MiB, other bank | 1 MiB, same bank |
| --- | --- | --- | --- |
| 1, 0 (as built) | 951 / 1,212 | 984 / 986 | 1,015 / 1,017 |
| 2, 8 | 1,107 / 1,510 | 1,551 / 1,558 | 1,929 / 1,940 |
| **4, 8 (chosen)** | **1,159 / 1,642** | **2,350 / 2,363** | **2,392 / 2,404** |
| 8, 8 | 1,106 / 1,628 | 2,140 / 2,154 | 2,141 / 2,155 |
| 16, 8 | 1,091 / 1,596 | 2,008 / 2,020 | 2,010 / 2,022 |
| 64, 8 | 1,218 / 1,220 | 1,928 / 1,936 | 1,929 / 1,936 |
| 64, 4 | 1,045 / 1,802 | 738 / 3,448 | 740 / 3,448 |

- **Chosen: turn 4, wait 8.** Best at 1 MiB ((card figure omitted) per direction, 2.3
  times today's card), (card figure omitted) at 4 KiB, and placement no longer matters.
- With turns of 64, C2H at 4 KiB is tied to H2C's page period (1.22 / 1.22).
- The wait must stay above H2C's gap between lines: at 4 cycles H2C loses
  its turn after one line at 1 MiB (0.74 / 3.45).
- With the host latency at 171 the chosen arbiter gives 1,239 / 1,697 at
  4 KiB: the cliff of miss 1 is gone, because lines no longer alternate.
- The Python model with the same arbiter: 1,146 / 1,644 and 2,280 / 2,293
  (−1 to −3 %).
- For v2 the turn stays 64: its streams are continuous, and turns of 8 cost
  29 % (section 7.4).

**The v2 headline is unchanged** (5.39 / 5.39 at 4 KiB both directions). The
tables in 7.1, 7.3 and 7.4 were re-run with the bank position of each stream
tracked: C2H with 64 B completions fell from 5.62 to 5.41 (the faster stream
drifts through the other's bank), a few 2.4 µs entries by 1 %. Reasons: v2 has no per-descriptor host round
trip in its data path, so there is nothing to lock; and it changes direction
once per 64 lines, so a wrong turnaround cost moves it little. If a row
change on the card cost twice the simulated value, the same-bank floor
would fall from 5.17 to about 4.9 GB/s (INFERRED arithmetic: 8 more cycles
per 128 lines).

## 8. Verification

### 8.1 What carries over and what changes

| Item | Rev 2 |
| --- | --- |
| `goblindma_engine_tb.sv` + `goblindma_hip_bfm.sv`, 5 configurations, phase 0 and the engine phases | carried: it drives `goblindma_top` through the HIP stream, BAR2 and the line port. Runs in Verilator (the model needs associative arrays) and elaborates in Icarus; unit benches run in both |
| **Real-DDR system bench** (`GOBLINDMA_TB_REAL_DDR`: lease adapter, fast path, memory service with page admission, fault manager, EMIF model) | **every perf, error, reset and identity test below runs here too**, not only in the behavioural bench. It is built first, with step 4 of section 9, not at the end |
| Sim tie-offs | none that differ from hardware. Each tie-off in a bench top is listed beside the platform top's connection and checked by a script (`recovery_quiesced` was the lesson); a difference fails `make check` |
| EMIF model in the system bench | gains a refresh-and-tracking block (133 of every 1,560 cycles), bank-change and turnaround costs, from section 11. The controller-in-the-loop bench of this document stays as a second, slower bench for the DDR side |
| Review probes (`tests/goblindma/review_probes/`) | run as regression tests that expect the fixed behaviour (B8), against v2 |
| `goblindma_ddr_lease_tb` | carried, plus the cases of section 3.6 |
| `goblindma_edge_tb` | ports adapted (512-bit lines, slot in the read record) |
| Mutations | first pass's 18 re-planted, plus section 8.4 |

### 8.2 Perf benches and thresholds

New `+perf` modes: `rx_gap_pct = 0` beside the existing 25 (brief), fixed
completion size, both directions at once, 4 KiB × 256 per direction. H2C
targets are set against `rx_gap_pct = 0`. Thresholds are the model value
less 5 %, in GB/s.

| Bench | DDR | Threshold | Model |
| --- | --- | --- | --- |
| 4 KiB both directions, 128 B completions, latency 200 | behavioural, no stall | ≥ 5.8 / 5.7 | 6.15 / 6.00 |
| same | real-DDR bench with the refresh block | ≥ 5.1 / 5.1 (4.65 / 4.65 before the lease step) | 5.39 / 5.39 (4.92 / 4.92) |
| same, streams placed in one bank | real-DDR | ≥ 4.9 / 4.9 | 5.17 / 5.17 |
| 4 KiB both, 64 B completions | real-DDR | ≥ 4.9 / 5.1 | 5.14 / 5.41 |
| 4 KiB H2C alone, 128 B / 64 B | both benches | ≥ 5.95 / 4.95 | 6.27 / 5.24 |
| 4 KiB C2H alone | both benches | ≥ 6.0 | 6.35 |
| 1 MiB H2C alone, C2H alone | both benches | ≥ 6.05 | 6.40 |
| existing mode (`rx_gap_pct = 25`, random completions), 256 KiB | behavioural | H2C ≥ 4.3, C2H ≥ 6.0 | 4.57 ceiling, 6.40 |
| latency 600 (2.4 µs), 4 KiB both | real-DDR | ≥ 4.35 / 5.75 | 4.61 / 6.09 |
| per-descriptor cost (4 KiB against 1 MiB, one direction) | both | ≤ 0.05 µs | 0.01 µs |
| counters | real-DDR | `no tag` zero; DDR direction changes ≤ 1 per 60 lines at the primary point; `idle with a packet waiting` under 1 % in C2H alone | section 10 |
| random backpressure on TX, RX and DDR with the data checks on | both | functional pass, no underrun, no overflow | — |

A bench result more than 5 % from the model is a bug in one of them and is
resolved before the next step.

### 8.3 Lifecycle and identity tests

- **Reset trial in simulation:** the equivalent of the card's 60-round trial.
  60 rounds, each: random traffic on both channels and both producers, a
  channel or engine reset at a random cycle chosen to cover every stage of
  section 4.2 (fetch in flight, descriptor FIFO non-empty, reads
  outstanding, drain mid-slot, line in stage A, lookup outstanding, lines in
  the command stage, DDR responses outstanding, staging non-empty, packet in
  the edge, CQ entry in the edge, TX stalled). Checks: the acknowledgement
  comes; nothing of the old generation arrives after it; the table of
  section 4.2 holds (each buffer's occupancy is asserted at the
  acknowledgement); the next session's data is byte-exact. Both benches.
- Reset in every channel state; reset during a DDR refresh block; reset with
  a quarantined tag; late completion after reset and tag reuse (B8).
- Queue fault: each status 2 to 5 at the first, a middle and the last
  prefetched descriptor; the record's fields; exactly one CQ entry; no CQ
  entry for the suffix; C2H suffix writes nothing to host memory; H2C status
  4 sets `partial`; resubmission after the acknowledgement is byte-exact.
- Prefetch: ring wrap, CQ full (fetch must wait), `SQ_TAIL` moving during a
  fetch, invalid descriptor behind valid ones, prefetch off behaves as v1.5.
- Sequencer input: offer held under backpressure, accepted exactly once;
  grant violations (range, context, epoch) retire with status 1 and touch no
  memory; sink full stalls only the sequencer; `SQ_HEAD` never moves for
  sequencer work; fairness (neither producer starves under a saturating
  other); reset with an offer pending and with accepted work in every stage.
- DDR: both directions with random page placement including the same bank;
  an injected block of 2,000 cycles (the long tracking update, section 11.5)
  with the data checks on.

### 8.4 Mutations added to the first pass's list

| Mutation | Caught by |
| --- | --- |
| slot freed before drained; tag reused before its last completion; CQ out of descriptor order; prefetch past `SQ_TAIL` (first pass) | data compare; model F3/F4; CQ order check |
| reset acknowledged before the edge's sent count reaches the frozen count | reset trial: CQ entry after the acknowledgement |
| reset acknowledged with a lease lookup or a line in the adapter outstanding | reset trial: buffer-state assertion |
| quarantine cleared by an engine reset | late completion after reset matched to a new read |
| C2H drain leaves a staging packet | reset trial: staging occupancy |
| fetch not stopped by a reset request | descriptor fetched after the request |
| CQ reservation off by one | CQ overflow under CQ-full |
| queue-fault record: failed and last-retired swapped; suffix end = issue cursor instead of fetch cursor; `partial` never set | record checks |
| CQ entry posted for a suffix descriptor | exactly-one check |
| sequencer descriptor advances `SQ_HEAD` | `SQ_HEAD` check |
| sequencer completion sent to the host CQ | CQ ledger |
| identity taken from the wrong FIFO entry (off by one) | sink identity compare |
| grant range check uses the start only | grant violation test |
| producer arbitration switches mid-descriptor | descriptor integrity |
| turn scheduler changes direction every line | counter threshold and the perf floor |
| turn counter never reloaded (one direction starves) | fairness check |
| lease: negative prefetch answer cached; prefetched generation replaced by current; `next` kept across flush | lease bench |
| C2H read window ignores the line FIFO occupancy | line FIFO overflow assertion |

## 9. Build order

The model is the oracle at every step: it is kept in step with each block,
and a bench more than 5 % away is a bug. Each step is verified alone before
the next starts. Card loads are separate, reviewed steps and need the
user's go-ahead.

| Step | What | Verified by |
| --- | --- | --- |
| 0 | **Card, no build:** today's image (0CzORQ) with both directions at once, 4 KiB and 1 MiB descriptors, card buffers placed in different banks and in the same bank (section 10, step A) | controller simulation: (card figure omitted) at 4 KiB rates, (card figure omitted) at large-descriptor rates; (card figure omitted) same bank (queue model (card figure omitted) and (card figure omitted)) |
| 1 | **First card build: v1.5 engine with a sticky turn arbiter and the DDR counters.** The arbiter (`l_pick` in `goblindma_engine.sv`) keeps the port for up to 4 lines and waits 8 cycles for the owner's next line before giving it away (after step A: was 64 lines; section 7.6). Plus indices 26 to 40 of the performance block | engine bench and real-DDR bench, both directions; RTL bench (after step A): 4 KiB (card figure omitted), 1 MiB (card figure omitted) |
| 2 | Edge TX former, continuous, 512-bit line FIFO | edge bench against the model's TX rules; back-to-back and store-and-forward mutations |
| 3 | Reorder RAM banks, slot field in the tag table | edge bench: every row against host memory; slot aliasing mutation |
| 4 | Real-DDR system bench with the refresh block; tie-off check script | the v1.5 engine in it reproduces the card's stall counters within 3 cycles per page |
| 5 | Tag and slot pool, admission, two-stage event check, timeouts, kills, quarantine | unit bench with a scripted event stream; F3, F4, F7 mutations |
| 6 | H2C drain, output FIFO, turn scheduler, DDR writer, retire | unit bench against the DDR model; turn mutations |
| 7 | C2H reader with the window, staging, packetiser | unit bench; error mid-packet |
| 8 | Descriptor path: three cursors, CQ reservation, queue-fault record, prefetch mode bit | ring wrap, CQ full, invalid behind valid, every status with a suffix |
| 9 | Second descriptor input, identity, sink, grant check | section 8.3 sequencer tests |
| 10 | Reset path through every stage; system bench, perf benches, reset trial, review probes, mutations; performance block | sections 8.2 to 8.4 in both benches |
| 11 | Lease adapter next-page entry (section 3.6) | lease bench; perf floor moves from 4.65 to 5.1 |
| 12 | **One** standalone fit (`GOBLINDMA_FIT_TOP=top`), then the platform build. The timing audit must report zero warnings; a failure follows the DESIGN_RULES procedure. No seed sweeps | audit; CDC check lists exactly the crossings of section 5.3 |
| 13 | Card validation (section 10) | predicted counters |

**Why step 1 is the first card build, not the edge former and not v2
whole.** The model says the edge former behind v1.5's engine gains 20 % on
C2H alone ((card figure omitted)) and nothing when both directions run, because
the DRAM turnaround then sets the rate. The turn arbiter is a few lines in
one module, removes the same-bank floor (to 1.16 / 1.64 at 4 KiB and 2.35 / 2.36 at 1 MiB in both placements), and
tests the model's largest new claim on the card with one build that also
carries the counters section 11 needs. v2 whole first would put that claim,
the new datapath and the new lifecycle on the card in one step, which is
the pattern the brief calls bad. Step 1's numbers are now from the RTL bench (section 7.6).

After step A: the numbers in this paragraph were re-done on the RTL bench
(section 7.6). Turns of 64 lines hold large-descriptor traffic to 1.9 / 1.9
GB/s because v1's H2C offers a line only every fourth cycle and keeps the
port while it does; turns of 4 lines give 2.35 / 2.36. That is a property of
v1's engine and goes away with v2's continuous streams.

## 10. Card validation plan

Each load needs the user's go-ahead. Counters refer to section 3.7.

| Step | Image | Run | Prediction | Counters |
| --- | --- | --- | --- | --- |
| A | 0CzORQ (loaded today) | both directions at once, 4 KiB and 1 MiB descriptors; card buffers 4 banks apart (line address differs by 512 lines mod 1,024), then in the same bank (equal mod 1,024 lines, i.e. card addresses equal mod 64 KiB) | 4 KiB and 1 MiB: (card figure omitted); same bank about (card figure omitted). Line-port stall 270 to 400 cycles per page (650 to 770 same bank) instead of 27 and 22 | existing `DDR_STALL`, `FASTPATH_STALL`, `DDR_ACTIVE` |
| B | step 1 build | one direction, ≥ 1 MiB | `waitrequest` with a command: 113 cycles per refresh interval (7.2 % of time); one burst in the 65–160 bucket per 1,560 cycles (128,200 per second), none above 160 except one per 58.5 ms; `afi_ctl_refresh_done` rises 128,205 per second and is high 63 cycles each; fast-path stall 18.6 (H2C) and 15.7 (C2H) per page | 26–39 |
| A2 (after step A) | 0CzORQ, no build | `--duplex` with one 16 MiB descriptor per direction (no descriptor boundary, so the lead cannot grow), same bank and other bank; then region B at A + 16 MiB + 56 KiB (one bank segment behind "same") | if the lead is the cause: same bank (card figure omitted) with a constant lead near 91 lines, other bank about 1.17, and the third placement about 0.6. If a row change costs more on the card than in simulation: same bank well below 0.86 | existing |
| C | step 1 build (turn 4, wait 8) | both directions, as step A | after step A: 4 KiB 1.16 / 1.64, 1 MiB 2.35 / 2.36, both placements within 2 %; line-port stall 27 to 30 cycles per lookup (today 277 to 456); one direction change per 4 lines at 1 MiB; one direction at a time unchanged (1.22 / 1.86 and 2.89 / 3.55) | 0x040–0x050, 40 |
| D | v2 (before the lease step) | 4 KiB both directions | 4.9 / 4.9 (4.7 / 4.7 same bank); H2C "no slot" about 135 cycles per page and "not its turn" about 76; C2H "not its turn" about 76; fast path about 12 per page each; lease stall about 7 per page | 3–14, 24–27 |
| E | v2 with the lease step | same | 5.4 / 5.4 with 128 B completions, 5.1 / 5.4 with 64 B; lease prefetch hits = pages; reorder slots peak 64; TX beats used 90 % | all |
| F | v2 | 4 KiB one direction | H2C 6.27 (128 B completions) or 5.24 (64 B); "no completion space" about 114 cycles per page, "head slot incomplete" about 51, DDR not ready about 18; C2H 6.35 with the read window full about 55 cycles per page | 3–20 |
| G | v2 | completion size and read latency | size 64 or 128 B decides which column of section 7 applies; mean latency about 160 engine cycles (0.8 µs) | 18–23 |
| H | v2 | 1 MiB descriptors, MPS 256 (`pci=pcie_bus_perf`) | one direction: C2H about 7.0, H2C per completion size; both directions: unchanged 5.4 / 5.4 (DDR-bound) | all |
| I | v2 | error drills and the 60-round reset trial as v1.5's Phase E, plus a queue fault with a suffix in flight | contract of section 4; record fields as in simulation | `FAULT`, `QF_*`, `RESET_STATUS` |

**Step A result (2026-11-16, CONFIRMED on the card, 12/12 pass, evidence `<archive>`):** the collapse is real. MB/s per direction, H2C / C2H: 4 KiB other bank 742 / 823, same bank 740 / 824; 1 MiB other bank (card figure omitted) (both), same bank 785–851 (both). Line-port stall per lease lookup 277 (4 KiB), 307–342 (1 MiB other), 415–456 (1 MiB same), almost all at the fast path. 1 MiB other bank matches the prediction; 4 KiB is about 25 % below it; the same-bank penalty is much milder than predicted (0.8 not (card figure omitted) at 1 MiB, none at 4 KiB).

**Recalibration after step A (2026-11-16).** Details and residuals in section
7.6. In short: the address map was decoded correctly; the 4 KiB shortfall is
a phase lock between the two channels' descriptor cycles, reproduced in an
RTL bench when the host read latency is 171 instead of 200 HIP cycles; the
same-bank figure of (card figure omitted) is right for lines that really share a bank
(bench (card figure omitted)) but the streams do not stay aligned. The 1 MiB same-bank
row is not reproduced (+18 to +23 %); step A2 is the run that closes it. The
turnaround cost itself was not changed: the card's 1 MiB other-bank rate
(5.8 to 6.4 cycles per line) agrees with the simulated 5.4 plus the measured
share of same-bank lines.


## 11. The DDR stall explained

### 11.1 What the card numbers say before any source is read

Fast-path stall as a share of wall time, large descriptors (CONFIRMED
arithmetic on the brief's table): H2C 19.9 ÷ (4.45 × 64) = 7.0 %; C2H
16.0 ÷ (3.61 × 64) = 6.9 %. The same share in both directions, at different
line rates, means a blocker that is periodic in time, not a cost per line or
per page. At 4 KiB the share drops (4.8 %, 4.6 %) because blocks that fall
in the gaps between descriptors are not seen.

Our pipeline hides part of every block. `FASTPATH_STALL` counts only when
the adapter's output stage holds a line the check stage cannot take, which
needs the two-entry command stage and the check stage to be full first:
three commands. The controller takes about five more before it raises
`waitrequest`. With a line every 4.45 cycles that is about 35 cycles per
block that no counter sees (CONFIRMED in source for the stage depths;
INFERRED for the controller's five). A 7.0 % visible share is 109 cycles per
1,560, so the block itself is roughly 130 to 145 cycles, more than twice
what refresh alone explains (52).

### 11.2 The mechanism

CONFIRMED in the generated source, read in place under
`build/ddr3-bist.SaBxbn/generated/synthesis/submodules/`:

- `alt_mem_ddrx_sideband.v`: `SAMPLE_EVERY_N_RFSH = 0` (line 155). With
  `cfg_enable_dqs_tracking` set (`CFG_ENABLE_DQS_TRACKING` =
  `USE_DQS_TRACKING` = 1 in `system_ddr3_mem_c0.v`), the refresh state goes
  to `DQSTRK` after **every** refresh (line 1247). There the controller
  keeps `int_stall_chip` set, waits for tRFC, raises
  `afi_ctl_refresh_done`, and waits for `afi_seq_busy` to rise and fall
  again.
- `sequencer_trk_mgr.sv`: on that request the tracking manager takes the
  AFI bus (mux select), runs activate, single read, sample, precharge-all
  through the read/write manager, and gives the bus back. It runs on the
  100 MHz sequencer clock (`PLL_NIOS_CLK_FREQ_STR`), through two Avalon
  interconnects and a bridge.
- Our sequencer program writes the tracking configuration at start-up
  (`initialize_tracking()`): sample count 7,500, delays `0x0f000100`,
  command addresses `0x000f5612`, 9 DQS groups (constants found in
  `system_ddr3_mem_s0_sequencer_mem.hex`). Every 7,500th sample it also
  reads the samples of all nine groups and updates the DQS-enable delays.
- One chip select, `CFG_ADDR_ORDER = 0` (chip, row, bank, column): a 64 B
  line is one burst; 128 lines fill a row's columns, then the bank
  changes; the row changes after 1,024 lines (64 KiB).

INFERRED from simulation (host-only, Verilator; section 11.7 describes the
benches):

- Tracking alone: 63 AFI cycles from `afi_ctl_refresh_done` to its release,
  every refresh (the first one after start-up takes 128).
- Whole block: one `waitrequest` burst per refresh interval, 113 cycles long
  with a line every 4 cycles and 128 to 135 at saturation. Made of: waiting
  for commands in flight and precharge-all (about 10), tRFC (52), tracking
  (63), re-activating the row (about 5).

### 11.3 The table, reproduced

Controller-in-the-loop simulation with a line generator at v1's cadence,
against the card (large descriptors), cycles per 4 KiB page:

| | Line port | Fast path | Adapter |
| --- | --- | --- | --- |
| H2C, card | 27.1 | 19.9 | 7.1 |
| H2C, simulation, admission answer after 10 cycles | 25.4 | 18.2 | 7.3 |
| H2C, simulation, answer after 7 | 22.5 | 18.1 | 4.4 |
| C2H, card | 22.4 | 16.0 | 6.3 |
| C2H, simulation, answer after 7 | 21.1 | 15.6 | 5.5 |
| C2H, simulation, answer after 10 | 24.0 | 15.6 | 8.5 |

The fast-path stall is reproduced to −9 % (H2C) and −2.5 % (C2H) with
nothing but refresh and tracking in the simulation.

### 11.4 Mechanism by mechanism

| Mechanism | Verdict | Share of the fast-path stall, v1 cadence | Evidence |
| --- | --- | --- | --- |
| Refresh with the precharge-all before it | fits, about half | about 62 of 130 blocked cycles | controller parameters; simulation |
| DQS tracking after every refresh | **fits, the missing half** | about 63 of 130 | source (CONFIRMED); 63 cycles (simulation) |
| Row and bank changes | real, but not visible at v1 cadence | 0 at one line per 4 cycles (3–4 cycles each, shorter than the three commands our stages absorb); 1.7 cycles per page at saturation | simulation: 383 bursts of ≤ 4 cycles in 49,160 lines, one per 128 lines |
| Command queue and look-ahead limits | ruled out as a stall | 0: the controller takes a command every cycle between blocks; look-ahead is what keeps a bank change to 3–4 cycles | simulation at saturation |
| Read/write turnaround | not in these measurements (one direction at a time). The dominant cost when both run: 4 cycles per change of direction, 12 when both streams are in one bank on different rows | 0 here | simulation, section 2.2 |
| ECC | ruled out | 0: full-line writes need no read-modify-write; no extra wait in simulation. Auto-correction after a single-bit error inserts a write; the card counted 58 since configuration | simulation; ECC registers (CONFIRMED) |
| Our command stage's registered waitrequest | adds no stall; it hides the first three commands of every block from `FASTPATH_STALL` (about 13 cycles per block at v1 cadence) | negative: about −2.3 cycles per page | source; simulation (`waitrequest` 113 against fast-path stall 101 per refresh) |
| Memory service priority port | UNKNOWN, small. The service's port is idle in the simulation. The admission lookup does not use the DDR | at most the residual | — |
| Rare long tracking update (every 7,500 refreshes, 58.5 ms) | real, negligible on average | one block of about 0.8k to 1.9k cycles (4 to 10 µs): 0.02 % | simulation with the sample count lowered to 4 |

**What remains.** H2C fast path at ≥ 1 MiB: (card figure omitted) measured, (card figure omitted)
explained (1.3 to 1.7 cycles per page, 7 to 9 %). 4 KiB H2C: (card figure omitted) measured,
18.0 in the model (5.9 unexplained; the 4 KiB rows depend on how v1's
descriptor cycle lines up with the blocks). Candidates: the service's
priority port, the exact line cadence of v1's H2C mover (pairs, not evenly
spaced), the controller's real AFI latencies. UNKNOWN which.

**The adapter part.** One lookup per page per direction. Stage A holds the
page's first line from the cycle after it loads until the answer returns:
the question is raised one cycle later, the service takes it, registers its
decision (states 0, 1, 4), probes the bad-page map (states 2, 3) and
registers the answer. With the answer n cycles after the question, stage A
is held n + 2 cycles more than for a hit. The line port sees that less one
line period, because the next line was not due yet: 7.1 + 4.45 = 11.6
(H2C) and 6.3 + 3.6 = 9.9 (C2H) cycles of hold on the card, so n is 8 to 10
(INFERRED). At saturation the full 9 cycles per page show (simulation, n =
7), and both directions wait, because stage A is shared. Asking for the
next page ahead removes it: the answer is back long before the 64 lines of
the current page are through (section 3.6). The remaining cost is zero for
a sequential stream and today's cost for the first page after an idle
period.

### 11.5 Confidence

- That tracking runs after every refresh and blocks the controller while it
  does: high (CONFIRMED in source).
- That refresh plus tracking is the fast-path stall: high. Three
  independent agreements: the time-periodic signature in the card counters;
  the simulated counters within 9 % and 2.5 % of the card's; the model
  built on it within 1.7 % of card throughput in both directions and both
  mover versions, with nothing fitted to throughput.
- The exact durations (63, 133): medium. The simulation has no PHY; the two
  clocks have a fixed phase; the read latency is assumed.
- Both directions at once (turnaround costs): medium for the mechanism,
  lower for the numbers. The card has never been measured this way.

### 11.6 What could shrink the block (not assumed)

| Option | Gain | Why not now |
| --- | --- | --- |
| Track every eighth refresh (`SAMPLE_EVERY_N_RFSH = 7`) | block 133 → about 78 on average; DDR time +3.5 % | a local parameter inside Intel's generated controller: changing it is modifying the IP. UNVERIFIED that tracking still follows temperature drift fast enough; the factory setting is the reference |
| Regenerate the EMIF without DQS tracking | block → about 70 | UNVERIFIED that the parameter editor allows it at 800 MHz; calibration margin over temperature would rest on the initial calibration alone |
| User-controlled refresh (`CTL_USR_REFRESH = 1`), placed at direction changes | hides part of the block behind the turnaround | the engine would own a DRAM retention duty; a controller regeneration; out of scope |

None is needed for the predictions of section 7.

### 11.7 Is a controller-in-the-loop simulation worth building?

Yes, and it now exists, because building it was the only way to turn the
arithmetic into a number.

- `build/goblindma-v2-rev2/trk-sim/tb.sv`: Intel's sequencer
  (`system_ddr3_mem_s0`) alone, Nios master forced idle, tracking
  configuration and the read/write manager's ROMs deposited from the
  generated hex files. Measures the tracking handshake: 63 cycles.
- `tb2.sv`: Intel's controller (`system_ddr3_mem_c0`) and the sequencer
  behind our real `goblindma_ddr_lease`, `ddr_line_fast_path` and
  `ddr_emif_command_stage`, with a line generator and the card's two
  counters. 31 cases in `cases.txt`, results in `ctl-results.txt`.
- Verilator, about 2 seconds per case. Intel's sources are referenced in
  place; the bench directory holds only the bench, a 100-line behavioural
  `altsyncram` / `altdpram` / `scfifo` (Verilator cannot take
  `altera_mf.v`) and the run scripts.
- Not modelled: the PHY and the DRAM (AFI read data is zeros after an
  assumed latency of 10 cycles, write latency 4), the memory service (an
  admission stub with a fixed delay), the engine. No DRAM timing checker:
  the controller's own timers are trusted.

Worth doing next (hand-off, mechanical): put the real memory service and
the v1.5 engine in front (replace the EMIF model of the real-DDR bench with
this controller), add a DDR3 AFI timing checker, and move the bench under
`tests/` with a script in `make check`.

### 11.8 Card counters that confirm it

Step B of section 10, all in the step 1 build:

1. `afi_ctl_refresh_done` rises (128,205 per second) and cycles high (63 per
   rise): tracking measured directly.
2. `waitrequest` burst histogram: one burst of 65 to 160 cycles per 1,560
   cycles and almost nothing between 17 and 64; bursts of ≤ 4 at one per 128
   lines only when the port is saturated; one burst above 160 per 58.5 ms.
3. Cycles with a command and `waitrequest` high: 113 per refresh interval
   at v1's cadence.
4. Fast-path stall by direction, and the lease stall, per page.

If 1 shows 63 and 2 shows the single mode, the explanation is CONFIRMED on
the card. If the burst is near 60 cycles instead, tracking is not running
as the source says and section 11 is wrong about half the stall.

## 12. Open questions

| # | Question | Closed by |
| --- | --- | --- |
| 1 | ~~Does the card collapse with both directions running?~~ **Closed by step A:** yes ((card figure omitted) at 4 KiB, (card figure omitted) at 1 MiB). The same-bank floor of 0.45 was not seen, see 12 | — |
| 2 | Is the block 133 cycles on the card, and is tracking 63 of it? | step B counters 28 to 39 |
| 3 | The residual H2C fast-path stall (1.3 to 1.7 cycles per page; 5.9 at 4 KiB) | step B histogram by direction; the controller bench with the real memory service and v1.5 engine (hand-off) |
| 4 | The host's completion size (64 B or MPS) and read latency | counters 18 to 23 at step G; it selects the row of section 7 |
| 5 | Relative bank placement of the two streams in real use | the driver can place card buffers 512 lines apart mod 1,024; with unequal rates the streams drift, and the same-bank column ((card figure omitted)) is the floor. Decide in the driver design whether to align allocations |
| 6 | Should tracking run less often (section 11.6)? | a user decision after step B, with a temperature-drift argument; not needed for the targets |
| 7 | Grant table layout and the sequencer's job protocol | the encode job protocol document (v1.5 Phase C, design only) |
| 8 | MRRS when MPS goes to 256 | unchanged from the first pass: raise MRRS to 512 on our endpoint; it does not matter for the primary target, which is DDR-bound |
| 9 | HIP regeneration items (larger RX buffer preset, 64 tags, multiple packets per cycle), each UNVERIFIED on this variant | only the RX buffer preset matters, and only above 1.6 µs host latency (4.6 instead of (card figure omitted) at 2.4 µs); decide after step G measures the latency |
| 10 | ~~Step 1's numbers come from the queue model~~ **Closed:** controller bench 1.95 / 1.95, RTL bench 1.93 / 1.94 for turn 64; the RTL bench then moved the choice to turn 4, wait 8 (section 7.6) | — |
| 11 | Other DDR clients' traffic during DMA (priority port) | counter of fast-path cycles lost to the service port, added with step 1 if cheap; otherwise the soak of Phase E |
| 12 | After step A: why is 1 MiB same bank (card figure omitted) on the card and (card figure omitted) in the model and RTL bench? Either the C2H lead does not grow at descriptor boundaries on the card, or a row change costs more with the real PHY | section 10 step A2 (no build). Then the step-1 counters: direction changes (40) and fast-path stall by direction (26, 27) |
| 13 | After step A: the host read latency with both directions running. The 4 KiB rows need (card figure omitted) µs; one direction fits (card figure omitted). Is it really lower, or is something else moving the card to the locked side? | read-latency counters 21 to 23 in the step-1 build, one direction and both. The step-1 arbiter removes the sensitivity either way |
| 14 | After step A: the same-bank row-change cost on the card (simulation: 12.45 cycles per line when every line alternates) | step A2's third run measures it directly |

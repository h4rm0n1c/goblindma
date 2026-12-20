# GoblinDMA 3: revision plan (draft for review, 2026-11-24)

Status: **D done. A and F were tried on the card with test personas of the PR shell ([x930613-pr-shell](https://github.com/h4rm0n1c/x930613-pr-shell)); those results are not part of this release. B and C are next.** Direction set by the user on 2026-11-24
([lessons page](GOBLINDMA_LESSONS_2026-11.md), section 8): fix what GoblinDMA
has, keep every gain, add no unnecessary complexity, keep logic light and
fast, and use the card's speed, in particular **higher clocks**. GoblinDMA
keeps its shell duties.

GoblinDMA is general infrastructure, not an AV1 part. Beyond the encoder it
must serve other users of the design, Ethernet work through the QSFP ports,
and a cluster of the user's eight further cards of this type in a dedicated
host. So every item is judged as the best combination of light, fast and
robust for many roles, not just for the encoder's 0.19 GB/s. This page replaces the parked list in
[GOBLINDMA_V3](GOBLINDMA_V3.md) as the plan; items taken from it are marked
"v3 n".

## 1. Where the speed is, and where it is not

| Part | Clock today | Can it go faster? | Evidence |
|---|---|---|---|
| Application region (role) | 200 MHz, the DDR controller's AFI clock (since 2026-11-21) | **Yes, about 1.5x.** The TXQ blocks close at 330-346 MHz alone (32x32 transform 330, 8x8 transform 346, 300 MHz targets); pipelined arithmetic closes 378-574 MHz; M20K about 450, DSP 500-600. The device is the fastest grade (C1). | Characterization (not published: Quartus characterisation results, held pending Intel licence clause 2.2.8 review), CONFIRMED fits of the blocks alone. Not yet at realistic fill in the role region (UNVERIFIED). |
| GoblinDMA engine and DDR side | 200 MHz | **No useful gain.** 512 bits at 200 MHz is 12.8 GB/s, already the DDR3-1600 peak; PCIe Gen3 x8 is about 7.9 GB/s raw. The engine is short of line rate because of bubbles, not clock. Its paths have 0.1-0.3 ns at 200 MHz; a 250 MHz engine was rejected in the 2.5 review. | [GOBLINDMA_PLAN](GOBLINDMA_PLAN.md), [V2.5 proposal](GOBLINDMA_V2_5_PROPOSAL.md) |
| PCIe edge | 250 MHz (hard IP `coreclkout`) | Fixed by the hard IP. | |
| DDR | DDR3-1600, 800 MHz memory clock | Already the DDR3-1600 speed grade's maximum. | |

So the clock gain belongs to the application, and the DMA gain comes from
removing bubbles. The role being tied to 200 MHz is the bigger limit on what
the card computes: the TXQ engine would do about 1.5x the blocks per second
on the same logic.

## 2. Items

Each item lists what changes, its cost, the number it must meet and how it
is tested. Every item is simulated in Icarus and Verilator, with DMA and
role traffic **running together** before any card step. Card steps need
approval one at a time, as now.

### A. Role memory traffic inside GoblinDMA's arbiter (removes the VERSION 4 bolt-on)

- **Status: in simulation (2026-11-24).** Role shares (H2C/C2H/role),
  Icarus and Verilator: 4/4/4 -> 2400/2400/2400 of 7200 accepted lines;
  8/8/1 -> 3386/3391/423; 1/1/16 -> 400/400/6400. All are within 10%
  relative error of their configured share. Maximum role waits with DDR
  ready are 8, 16 and 2 cycles. Per-line round robin, skipped clients,
  solo-role saturation, random gaps, all-byte checking, and role flush with
  200 DMA lines continuing pass; all three routing/discard/weight mutants
  fail. All 16 published role-idle engine performance records have exactly
  the baseline cycle counts, including real DDR. At host latency 40,
  256 KiB descriptors give H2C/C2H 15.44/17.62 bytes per AFI cycle in the
  model and 15.01/17.62 through the real DDR chain; 4 KiB prefetch gives
  15.36/17.04. Evidence: `build/gdma3-a/perf-compare.log` and `SUMMARY.md`;
  the full-engine concurrent-role test is completing verification.
  Fits and hardware validation remain coordinator work.
- **Timing fix after the first fit (2026-11-25).** Fit `mNFavL` failed
  the AFI clock at -1.470 ns (TNS -216.8): every failing group ended at the
  lease adapter's `a_hit`, fed through 11-14 logic levels from the
  arbiter's policy/weight decode and the channel line-valid. Fix by
  structure: the weights and policy bits are registered inside the arbiter,
  and a one-line register slice (`goblindma_line_slice`) sits between the
  arbiter and the lease adapter, so the hop starts at registers. Cost: one
  cycle of line-port latency. Simulation, model DDR: rates within
  -0.25..+0.37 % of before; real-DDR H2C 2.2-2.7 % faster; C2H unchanged.
  Combined A+F fit: passes (F7Bp0w, 2026-11-25; see item F).

- **Change:** the role becomes a third requester of GoblinDMA's line
  arbiter, beside host-to-card and card-to-host, through the **one** lease
  adapter. `pr_ddr_fabric`'s second lease adapter and its merges in front of
  the memory service go. Role-side port contract unchanged except its clock
  (item F).
- **Bandwidth split (decided by the coordinator, at the user's request):**
  generalise the existing 2.5 batching arbiter (`BATCH_LINES`,
  `IDLE_LIMIT`, [CTRL](GOBLINDMA_CTRL.md)) from one shared batch size to
  one per requester: host-to-card, card-to-host and role each get a
  BATCH_LINES weight. The port goes round the requesters that are offering
  lines; each keeps it for up to its weight in accepted lines, and loses it
  early after IDLE_LIMIT cycles without a line. This is weighted
  round-robin, and it is chosen because:
  - **It is work-conserving.** An idle requester's share goes to the
    others, so DMA alone still gets the whole port (rates unchanged with
    the role idle), and an encoder whose DMA need is small gets nearly all
    of it. A fixed reservation would waste what it reserves.
  - **It guarantees a minimum and bounds waiting.** With everyone busy,
    requester i gets at least weight_i / sum of weights of the lines, and
    waits at most the other requesters' weights plus their idle limits.
    No requester can starve another.
  - **One mechanism serves every use.** The host sets the weights: DMA
    heavy for a network or cluster node, role heavy for the encoder.
  - **It costs almost nothing.** It is the arbiter we have, measured on
    the card, with two more 8-bit registers and a three-way pick in place
    of two-way. Batching also keeps DDR read/write turnarounds rare, which
    is why it doubled duplex in 2.5.
  - Default weights 4 / 4 / 4 (each a third when all are busy), set by
    `goblindma_start()` like today's batch 4 / idle 8. The arbitration
    counters gain the role's lines and waits.
- **Cost:** less logic than today (one lease adapter instead of two).
- **Must meet:** with the role idle, DMA rates equal the pre-VERSION 4
  images (4 KiB 2.83 / 3.09 GB/s, duplex 2.28 / 2.09). With the role
  streaming, DMA keeps its configured share and the role gets the rest;
  numbers measured in simulation first, then on the card.
- **Test:** the engine benches plus a three-requester contention bench;
  ROLD and TXQ-from-DDR as role traffic.

### B. Lease lookahead (v3 2)

- **Change:** look up the next page's lease while the current page streams,
  hiding 6-7 cycles per 4 KiB page. Now benefits all three requesters.
- **Cost:** small (one lookahead slot per requester).
- **Must meet:** no lease stall between consecutive pages in the stall
  counters; ownership and retirement checks unchanged (fault benches).

- **Status (2026-11-27):** implemented in `goblindma_ddr_lease.sv`
  (`PF_LINE` 16) together with one cached lease per requester and direction
  ({role, write}; the per-direction cache thrashed when the arbiter
  interleaved role and DMA lines). `lookups` now counts only lookups a line
  waited for; new `prefetches` output (not yet on a BAR register).
  Lease bench (Icarus and Verilator): 6 sequential page streams 2 demand
  lookups (was 6), 505 cycles (was 542); warm page crossings 0 lease-wait
  cycles; DMA/role interleave 2 lookups; a refused lookahead and a held
  answer for a retired page are never used (both mutations caught).
- **Card (2026-11-28, CONFIRMED):** base `catapult-diag.M2mIUe` (SOF
  a10bb5b5, wide role region X127-201, goblindma_region X5-99), 0 negative
  slack; goblindma_region 17,326 ALMs (+11 vs MaHaJt). 16 MiB live and
  duplex DMA PASS; lease lookups 8,192 -> 2 per run, DDR stall cycles
  -36 % live / -29 % duplex; live 2,930/3,252 MB/s, duplex 2,390/2,193 MB/s
  (unchanged: the duplex limit is the line-path bubbles, item C). Evidence:
  `build/hw-evidence/leaseb-actions-*.log`.

### C. Bubble-free line path (v3 1)

- **Change:** ready-line storage with strict credits for host-to-card, and
  the 512-bit path with registered RAM reads, so the line port can move one
  line per clock.
- **Cost:** about 61-72 M20K (proposal estimate), modest logic; to be
  measured after each step.
- **Must meet:** at least 3.5 GB/s each way in duplex to accept (user
  decision: GoblinDMA must serve uses far beyond the encoder's need); the
  model's 4.1-4.7 GB/s is the aim (INFERRED). Single direction no worse.

### D. Timing margin (fixes the thin 200 MHz groups)

- **Change:** register or split the status mirror's wide change-compare
  (v3 5); pipeline the remaining 7-10-level groups (`t_prog`, `cq_tail` to
  `desc`, `ctrl_mirror` to `rq_addr`); keep the GoblinDMA floorplan.
- **Must meet:** every GoblinDMA 200 MHz path group at +0.3 ns or better in
  the base fit (above the measured fit-to-fit noise of about 0.2 ns), so
  later features do not reshuffle failures.
- **Order:** first, so A-C are built on margin.
- **Result (2026-11-24, base fits, no card step):** structural fixes to
  the timeout scan (registered RAM read, stale-sample guard), arbiter late
  flag, watchdog flags, prefetch queue-space terms, sequencer-input
  open/flush and decode, status-mirror chunked compare, C2H staging full
  flag, lease refusal counter, BIST threshold, ring-mask decode. AFI setup
  worst slack +0.092 ns (`0PAgbv`) -> +0.290 (`XviicG`) -> +0.255
  (`urNeTN`); AFI paths under +0.3 ns 688 -> 1 -> 23. All GoblinDMA,
  PR-shell, memory-service suites, `make check` and DMA throughput in
  simulation unchanged. Remaining under +0.3 in `urNeTN`: Intel EMIF
  internal, the VERSION 4 fabric (removed by A), and two 6-level channel
  groups (`sq_head`/`fcur` into the SQ check and the fetch address),
  folded into item A. Not done, by decision: the reorder-data stage
  (about 1,000 register bits; its first version corrupted data) and other
  stages not needed for the target. Evidence: build/gdma3-d/.

### E. Page tables (lighter)

- **Change:** decide between keeping the 1M x 1 bitmaps and a smaller
  structure (for example ownership per larger granule, with 4 KiB
  retirement kept). Decision after D's fit shows what the tables still cost
  in placement.
- **Must meet:** fewer M20Ks than today and no 0-level address paths.

### F. Fast role clock (the higher-clock item)

This item belongs to the PR shell ([x930613-pr-shell](https://github.com/h4rm0n1c/x930613-pr-shell)). Its design notes
and card results are not part of this release.

## 3. Not in this revision

Function-level reset and multiple users (v3 3), the full fault-injection
and soak matrix (v3 4), extra stall counters (v3 6) unless a result needs
them, and the DDR ECC investigation (parked by the user).

## 4. Order

1. D (margin) in the current base, measured by fit alone.
2. A and F designed together as one shell revision (both change the shell;
   one persona rebuild). F's test persona proves the clock first.
3. B, then C, each a fit and, with approval, a card step.
4. E when D's fit shows the tables' placement cost.

Logic budget: GoblinDMA is about 13k ALMs today. Target: no net ALM growth
across A-D (A removes logic; C mostly adds M20K). Record the balance audit
at every fit.

## 5. Decisions (user, 2026-11-24)

1. Role clock: each persona chooses its frequency (item F).
2. Bandwidth split: left to the coordinator; weighted round-robin on the
   existing batching arbiter, programmable per requester (item A).
3. Duplex acceptance 3.5 GB/s each way stands: GoblinDMA must be the best
   combination of light, fast and robust for many roles (Ethernet, a
   multi-card host), not only the encoder.

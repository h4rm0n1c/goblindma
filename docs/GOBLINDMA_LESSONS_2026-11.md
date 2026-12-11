# GoblinDMA: lessons for the next version (2026-11-24)

Status: **stocktake and direction (user decisions 2026-11-24, section 8).**
This page records what GoblinDMA and the partial-reconfiguration shell built
around it taught us from v1.5 to shell VERSION 4, and the flaws a GoblinDMA
version revision must fix. [GOBLINDMA_PLAN](GOBLINDMA_PLAN.md) and
[GOBLINDMA_V3](GOBLINDMA_V3.md) stay the record of what was planned before.

Evidence labels follow `AGENTS.md`. "On the card" means CONFIRMED on our card.

## 1. Why this page exists

To let the AV1 encoder's compute block fetch its work from card memory, the
coordinator added a memory port for the loadable application (shell
VERSION 4, 2026-11-24). It was patched onto GoblinDMA's memory path at the
last minute: a second lease adapter, a merge in front of GoblinDMA's single
memory-service client, and three register stages on the admission path to
make timing. It works on the card, but it cost performance and margin that
earlier GoblinDMA work had earned, and the trade-off was not put to the user
first.

GoblinDMA carrying the shell's duties (the application's register window,
the PR loader, the card-side job input and output, and application memory)
is intended and stays. The problem is how the last addition was made, on top
of longstanding flaws (section 5). Together they call for a version
revision: fix what GoblinDMA has, keep everything it gained, keep the logic
light and fast, and use the speed the card has to spare.

## 2. Names used on this page

| Name | What it is |
|---|---|
| GoblinDMA | Our PCIe DMA engine: moves data between host memory and card DDR. Registers on BAR2, platform control behind BAR0. |
| Memory service | The card's DDR manager: page allocator, page ownership, bad-page retirement, ECC health. It has two clients today: client 0 is the startup self-test, client 1 is host DMA (GoblinDMA). |
| Page / lease | DDR is handed out in 4 KiB pages. GoblinDMA checks each page's owner and health before touching it ("lease"); a page that is not allocated to client 1, or retired, is refused. |
| Shell, role, persona | Partial reconfiguration (PR): the shell is the fixed part of the FPGA image (PCIe, GoblinDMA, DDR, platform). The role is a region that can be reloaded over PCIe while the shell keeps running. A persona is one bitstream for that region. |
| ROLA, ROLB, ROLM, ROLD, TXQ | Test and application personas of the unpublished PR shell. Their card results are not part of this release. |

## 3. What GoblinDMA does well (keep)

Measured on the card (CONFIRMED; [GOBLINDMA_PLAN](GOBLINDMA_PLAN.md)):

| Measure | Result |
|---|---|
| One direction, 4 KiB descriptors (with prefetch) | (card figure omitted) host to card, (card figure omitted) card to host |
| One direction, 1 MiB | (card figure omitted) |
| Both directions at once, 4 KiB | (card figure omitted) each way |
| Soak | 2 hours: 202 M descriptors, 3.29 TB each way byte-checked, ECC/AER/kernel log unchanged |
| Lifecycle | 60-round reset trial with both directions loaded, 0 faults; crash and reattach; sticky faults; watchdogs; completion ledger |
| Platform event interrupt | On the card in `gTaqFC` |

The AV1 encoder needs about 0.19 GB/s from the host, so throughput is not
what limits the next version. Robustness, structure and area are.

Methods that worked and carry forward unchanged:
- Simulate every change in Icarus and Verilator, including random initial
  state; the two engines disagree in useful ways.
- Mutation checks on testbenches.
- Read every fit for what the tool did (inference, duplication, clock
  promotion), not only for slack.
- Separate approval and a full log for every hardware action.

## 4. What the VERSION 4 patch cost

### 4.1 The application's memory path was bolted on (VERSION 4)

`pr_ddr_fabric` gives GoblinDMA and the role one `goblindma_ddr_lease`
adapter each, then merges both into GoblinDMA's single client of the memory
service (`admission_mux2`, `ddr_line_mux2`). What that costs:

- **Shared path, no scheduling.** Role and DMA traffic compete for one
  admission path and one client port with a plain merge. On the card, with
  ROLD running alongside DMA, DMA fell from (card figure omitted) and
  the role saw stalls (CONFIRMED, small). A real encoder load would cost
  more (INFERRED).
- **Latency added for timing.** Three register stages on the admission path
  were needed to pass timing, on every lookup, for DMA as well as the role.
- **Timing margin spent.** The role path stretched the static placement: the
  first VERSION 4 base failed at -0.296 ns because GoblinDMA's fast path
  moved 15 columns and the admission hop crossed 57 columns. It passed at
  only +0.092 ns after the registers.
- **Lease logic duplicated** rather than shared: two adapters, two lookup
  streams, one memory service.

The buffer model itself is conventional and can stay: the host allocates
card buffers, DMA fills them, and the application is handed their
addresses (section 8, question 2).

### 4.2 Not yet used: the memory service's own client slots

`ddr_multi_client_memory_service` is parameterised by `CLIENT_COUNT`, with
per-client allocation. The top level uses two clients (client 0 the startup
self-test, client 1 host DMA). Its application request mux
(`ddr_application_client_mux`) keeps only one request outstanding by design.
Whether the role's traffic is better scheduled inside GoblinDMA's line port
or as a properly scheduled client of the memory service is a design choice
for the revision.

## 5. Flaws found in GoblinDMA itself

Each was found and fixed or worked around; together they show the structure
is at its limit.

| # | Flaw | How it showed | State |
|---|---|---|---|
| 1 | **Timing margin is thin.** Many 200 MHz path groups (channel `o_rd` chain, `t_prog`, `cq_tail` to `desc`, `ctrl_mirror` to `rq_addr`, status mirror) have 0.1-0.3 ns. | Several fits failed, each on a different GoblinDMA group | Worked around: channel head-register pipeline and a GoblinDMA floorplan region. Margin is still thin. |
| 2 | **Status mirror: one huge change-compare.** `word_mirror_cdc` compares a 540-1,250-bit word to decide every load enable. | 273 of the 300 worst AFI paths on `XZQhSD`; C3 fit failures | Registered compare in `word_mirror_cdc`; the structure remains (v3 item 5). |
| 3 | **Synthesis rewrote intended structures.** `t_rows` re-inferred as RAM despite `ramstyle "logic"` (Auto RAM Replacement, Warning 276020); a `free_tag` register folded into a RAM address; a small dual-clock RAM left in registers (unsynchronised crossing, -3.6 ns). | Fits `E1rJdO`, `VVWmHv` and a later fit | Fixed by isolating modules; now design rules. |
| 4 | **Page tables are huge and duplicated.** Page owner (two copies for a second read port) and bad-page map are 1M x 1 each, 64 M20Ks per copy; one address register drives 64 blocks. | Fits 4-6: 0-level paths with 5 ns routes; 256 M20Ks pushed GoblinDMA away from its neighbours | Deduplicated (-64 M20Ks), address registers copied (`MAX_FANOUT`). The page-table architecture itself is unchanged. |
| 5 | **Cross-channel reset coupling.** A reset of channel 0 under load left channel 1 with 62 descriptors stuck and no error. | Card reset trial rounds 21 and 51 | Fixed in v1.5 Phase B (60/60 since). Lesson: per-channel independence must be designed, not assumed. |
| 6 | **Direction switching and buffering.** The arbiter alternated per line; host-to-card offered a line only every fourth cycle; duplex was (card figure omitted) each way. | `0CzORQ` duplex runs | Batching took duplex to (card figure omitted). The 128-line ready storage and bubble-free 512-bit path were parked (v3 item 1). |
| 7 | **Lease cost per page.** 6-7 cycles per 4 KiB page in the lease adapter (about 2.5 %). | CONFIRMED stall split | Parked (v3 item 2). |
| 8 | **Area.** GoblinDMA is about 13k ALMs; the whole image about 27k against the 19.6k the AV1 budget assumed. | Fit reports | Every DMA feature comes out of encoder headroom. |
| 9 | **Host lifecycle gaps.** Single open user; function-level reset unknown; recovery needs a bus reset with approval. | Review finding I8, v1.5 Phase D | Parked (v3 item 3). |
| 10 | **DDR ECC jump, unexplained.** After the VERSION 4 base load: 254 corrected and 4 uncorrectable errors, against 4-52 and 3 on earlier loads, same last address; not rising. | Card reads 2026-11-24 | UNKNOWN cause. Must be understood before trusting a shared memory design. |

## 6. Partial reconfiguration shell

The PR shell findings are not part of this release.

## 7. Lessons

1. **No last-minute bolt-ons to a tuned block.** A new port on GoblinDMA is
   designed into its arbitration, lease and placement like any other
   feature, with its performance cost measured before it is called done.
2. **Share what already exists.** One lease path and one scheduler for every
   requester (DMA directions and the application), not a second copy and a
   merge in front.
3. **The shell contract changes rarely.** Every shell change invalidates
   every persona, so shell revisions are planned, not incidental.
4. **Design timing margin larger than placement noise.** If a block's
   worst groups sit within about 0.3 ns, the next feature anywhere in the
   image breaks it. Pipeline and floorplan before adding, not after a
   failing fit.
5. **No wide compare or wide table read without registers on both sides**,
   at every instance width. Most fit failures came from this.
6. **Measure the shared resource with real contention.** The VERSION 4
   simulations never ran DMA and the application together; the card did,
   briefly. Next time, contention tests come before the card.
7. **Stop at an architectural limit and say so.** Meeting a milestone by
   routing around a limit hides it. Surface it with options first.

## 8. Decisions and open questions

Decided by the user (2026-11-24):

1. **Scope:** a GoblinDMA version revision that fixes the flaws in place:
   the VERSION 4 bolt-on (section 4) and the longstanding issues (section 5).
   Keep every gain in section 3, add no unnecessary complexity, keep logic
   use light, keep 200 MHz with real margin. GoblinDMA keeps its shell
   duties.
2. **Use the card's speed.** The card has far more bandwidth than the
   encoder's needs (section 3); the revision should take the cheap
   throughput items that were parked (v3 items 1 and 2), not leave the
   headroom idle.
3. **DDR ECC jump:** parked. Watch the counts on every load; investigate if
   they rise.
4. **This round:** VERSION 4 stays on the card as a test platform.

Open (to settle in the revision's design):

- **Buffer sharing.** The conventional model (OpenCL/XRT-style buffer
  objects, Microsoft's Catapult shell): the host runtime allocates card
  buffers, DMA fills them, the job is given their card addresses, and the
  runtime keeps the host off a buffer while a job uses it (submission and
  completion order). Hardware protection, where present, is coarse. Our
  per-page lease check is stricter than that and can stay if it is cheap.
- **One scheduler or two.** Schedule the role inside GoblinDMA's line port
  next to the two DMA directions, or as a scheduled client of the memory
  service (section 4.2).
- **Page tables.** Keep 1M x 1 bitmaps, or a coarser or smaller structure
  that frees M20Ks and removes the fan-out problem at its source.

## 9. Work in hand at this point

- **Committed:** VERSION 4 and the drain test.

# GoblinDMA Phase C design note (draft for review, 2026-11-19)

Status: **design agreed 2026-11-19**: the user accepted every recommendation in section 10. Implementation progress is in section 11. This is
step 2 of the [GoblinDMA plan](GOBLINDMA_PLAN.md): v1.5 Phase C
([v1.5 plan](GOBLINDMA_V1_5_PLAN.md#phase-c-features-with-identity-second-card-build))
merged with 2.5 steps 5 and 7
([2.5 proposal §8](GOBLINDMA_V2_5_PROPOSAL.md#8-migration-from-v15)).

It covers:

1. descriptor prefetch with separate fetch, issue and retire cursors;
2. the queue-fault record that makes prefetch safe (review finding I6);
3. the second descriptor input for a card sequencer, with grants, identity
   and its own completion sink;
4. the encode job protocol, as a pointer to a separate short spec.

Everything new is off at reset. A host that does not ask for it gets the
exact v1.5 behaviour of image `1H2ej2`.

## 1. Why: what prefetch is for

CONFIRMED (card, `1HNa59` and `0CzORQ`): each descriptor costs a fixed
1.93 µs on H2C and 0.93 µs on C2H. The cost comes from the serial
FETCH → CHECK → DATA → CQ channel ([GOBLINDMA_ENGINE](GOBLINDMA_ENGINE.md#throughput)).
At 4 KiB that is most of the time:

| One direction, 16 MiB | Data time per 4 KiB | Fixed cost | Measured |
|---|---|---|---|
| H2C | 1.44 µs at (card figure omitted) | 1.93 µs | (card figure omitted) |
| C2H | 1.17 µs at (card figure omitted) | 0.93 µs | (card figure omitted) |

The measured rates match data time plus fixed cost to within 1 %.

CONFIRMED (card, `1H2ej2` counters): with both directions running at 4 KiB,
the H2C channel has no line to offer for about 1.56M cycles per run. 4 KiB
duplex is limited by H2C line supply, which is this same serial gap.

A kernel driver will send one descriptor per 4 KiB page (user decision,
2026-11-15). So the 4 KiB rate is the rate a real driver sees.

## 2. Targets (set before the build, per the v1.5 exit criteria)

INFERRED model: the fixed cost falls to the descriptor switch, about 20
cycles (0.1 µs). This needs three overlaps: at least two descriptors fetched
ahead, H2C host reads for the next descriptor issued while the current one
drains (section 3.3), and the CQ write overlapped with the next
descriptor's data.

| 16 MiB in 4 KiB descriptors | Model | Proposed acceptance |
|---|---|---|
| H2C alone | (card figure omitted) | ≥ (card figure omitted) |
| C2H alone | (card figure omitted) | ≥ (card figure omitted) |
| Both at once, batch 4 / idle 8 | about 2.0 each way | ≥ (card figure omitted) each way |
| Large descriptors, alone | (card figure omitted) | no worse than `1H2ej2` |

The duplex figure is the weakest estimate: the 1 MiB duplex rate
((card figure omitted) each way) is the ceiling it approaches.

## 3. Prefetch

### 3.1 Cursors and queue

Per channel, three cursors over the host SQ, all 16-bit ring indices:

| Cursor | Meaning | Visible to the host |
|---|---|---|
| `fetch` | next SQ entry to read from host memory | new register (read only) |
| `issue` | next fetched descriptor to start DATA | new register (read only) |
| `retire` | next descriptor to get its CQ entry; this is `SQ_HEAD` | `SQ_HEAD`, as today |

`retire ≤ issue ≤ fetch ≤ SQ_TAIL`, in ring order.

- `SQ_HEAD` keeps its v1.5 meaning: an entry is consumed only when retired.
  The host never overwrites entries between `SQ_HEAD` and `SQ_TAIL`, so
  fetched descriptors cannot change under the engine. A fetched descriptor
  is never fetched twice.
- **Descriptor queue:** 8 entries of 32 bytes per channel, one MLAB block,
  with a registered read (design gate: register RAM outputs).
- **Batched fetch:** one read request covers up to `min(8 − queued,
  SQ_TAIL − fetch, entries to the ring end, read_rows)` descriptors. One
  descriptor is one 32-byte row, so MRRS 512 fetches up to 16; the queue
  limits it to 8. Fetch reads use the shared tag pool, exactly as today.

### 3.2 Reservation before fetch

Completion space is reserved before a descriptor is fetched (finding F14,
extended): `fetch − retire` never exceeds the free CQ slots. Every fetched
descriptor therefore has a CQ slot, or a fault-record entry if it is
aborted (§4). A full CQ stops fetching. It never stops retirement of work
already accepted.

### 3.3 Overlap

- **CHECK** runs on the descriptor at the queue head when it issues, with
  the same rules as v1.5. A descriptor error (status 1) is reported in
  order, at its own position.
- **DATA, C2H:** one descriptor at a time, in order, as today. C2H data
  starts with DDR reads, which return in a few cycles, so having the next
  descriptor already fetched and checked removes nearly all of its fixed
  cost.
- **DATA, H2C:** the issue side and the release side become separate. The
  issue side starts host reads for descriptor *k+1* as soon as *k*'s reads
  are all issued, within the 32-tag limit. The release side keeps writing
  *k*'s rows to DDR. Each side keeps its own descriptor context (host
  address, card address, rows), and the existing order FIFO of tags carries
  the boundary. Without this overlap every H2C descriptor still waits a full
  host read round trip (about 1 µs) before its first data arrives. Fetching
  ahead alone would then reach only about 1.7 GB/s at 4 KiB (INFERRED: 1.44
  µs of data plus about 0.95 µs of read latency).
- **CQ:** the CQ entry for descriptor *k* overlaps DATA of *k+1*. A small
  retire FIFO (8 entries per channel) holds the cookie, byte count, flags
  and, for H2C, the count of lines still awaiting DDR acknowledgement. H2C
  retires *k* only when all its lines are acknowledged (F8 unchanged). DDR
  write reports arrive in issue order, so the FIFO stays in order. CONFIRMED
  by code reading, 2026-11-19: `ddr_line_fast_path` reports every write
  (`write_complete`, with `write_error` on a refusal) from its single
  request buffer `b` as that buffer is consumed, so in acceptance order.
  `goblindma_ddr_lease` passes the reports through unchanged, except while
  flushing.
- C2H keeps its posted ordering: the CQ entry follows the descriptor's last
  data packet through the same posted arbiter (F8 unchanged).

### 3.4 Leases: not in this build (recommended)

The lease adapter costs 6–7 cycles per 4 KiB page per direction (CONFIRMED,
2026-11-16 stall split): about 2.5 % at 4 KiB. A next-page lease lookahead
would touch the authority path in `goblindma_ddr_lease`, which the
memory-service review treats as the trust boundary. **Recommendation:**
leave leases as they are in Phase C. Reconsider at 2.5 step 6, where the
shared DDR scheduler changes that path anyway.

## 4. Faults with work in flight (finding I6)

With prefetch, more than one descriptor can be past `retire` when an error
happens. On H2C, descriptor *k+1* can already be writing DDR when *k* gets a
late DDR error.

**Rule:** the first error stops fetch and issue. Work already accepted then
drains, as in v1.5. The channel then posts one CQ entry, for the failed
descriptor, with its status. It records a **queue-fault record** and stops.
Younger descriptors get no CQ entry. The record classifies them instead:

| Field | Meaning |
|---|---|
| `valid`, `generation` | record present; counts per fault |
| `source` | host ring or sequencer (§5) |
| `failed` | SQ index (or sequencer sequence) of the failed descriptor |
| `last_retired` | last index that got a success CQ entry |
| `issued_end` | younger descriptors up to here **started DATA**: destination may be partly written |
| `fetched_end` | descriptors after `issued_end` up to here were fetched but **never started**: no side effects |
| `stage`, `status`, `address` | where and why it failed |

The host library then completes the suffix exactly once:

- `(failed, issued_end]` as **partial / unknown**;
- `(issued_end, fetched_end]` as **not started**, safe to resubmit;
- anything after `fetched_end` was never read and stays the caller's.

**Aborts too.** The record is also written when a reset or soft fault
stops the channel with work past `retire`. Today the descriptor that was
mid-DATA at an abort is reported as aborted, even though it may have
written part of its destination. The record fixes that for v1.5 behaviour
as well.

**Lifetime.** The record survives the channel reset. It is cleared when the
channel is next enabled, so the library reads it after the reset
acknowledgement and before restarting. It needs no host acknowledgement and
cannot be lost between drain and reset.

**Library rule.** Using its own ring view (`head` and `tail` before the
reset), the library completes `[head, issued_end)` as partial and
`[issued_end, tail)` as not started. On an image without the record it
keeps today's behaviour: all of them are aborted.

No rollback is promised. Bytes = 0 in an error CQ entry is not proof that
nothing was written (as the review notes).

**Opt-in:** prefetch is enabled per channel by a POLICY bit. Only a library
that implements the suffix rule sets it. An old v1.5 client, or the bit
left at 0, gets one-descriptor-at-a-time behaviour and today's fault
contract. This is the "negotiated feature" the review asks for.

## 5. Second descriptor input (sequencer)

Per the [review contract](GOBLINDMA_REVIEW_2026-11-15.md#required-second-descriptor-input-contract).

### 5.1 Port

On `goblindma_top`, per channel, 200 MHz, ready/valid:

- **Descriptor in:** `{host_iova, card_addr, length, flags}` in the host
  descriptor layout, plus identity `{source[1:0], context[7:0], epoch[31:0],
  job[31:0], sequence[31:0]}` and `grant[1:0]`. The offer must stay stable
  until it is accepted. A reset cancels an unaccepted offer.
- **Completion sink out:** identity, status and bytes for each accepted
  descriptor, exactly once, including abort. The sink has its own ready.
  Its backpressure stops sequencer acceptance only, never host CQ
  accounting.

### 5.2 Authority: grants

The host writes up to **4 grants** in the extension block while the
channel is disabled. Each grant holds:

- context, epoch;
- host IOVA base and limit;
- card page base and limit;
- direction permission;
- valid.

A sequencer descriptor is accepted only if every check passes:

- its grant is valid;
- context and epoch match;
- both full ranges lie inside the grant, using widened end-address
  arithmetic.

Otherwise it is refused at the port with a reject count and a fault-record
entry. It never reaches the queue. The DDR lease check still applies
underneath, so a grant can only narrow access.

### 5.3 Merge, retirement and reset

- **Arbitration:** round robin between the host queue head and the
  sequencer queue head, per channel, at descriptor boundaries only.
- **Identity:** every queued and retire-FIFO entry carries its source. Host
  entries alone advance `SQ_HEAD` and write the host CQ. Sequencer entries
  complete to the sink.
- **Resources:** sink space is reserved at acceptance, like CQ space for
  host entries (§3.2).
- **Reset:** one reset covers both producers. Every accepted sequencer
  descriptor gets a terminal sink record (abort if not done). Its slot was
  reserved, so reset never needs the sink to be drained by someone else.
- **Epochs:** grant reuse requires a drained channel and a new epoch.

### 5.4 Off by default

The sequencer input is enabled per channel by a POLICY bit. Writing it is
refused unless at least one grant is valid. The platform ties the port to
idle until a producer exists.

## 6. Register and ABI changes

Additive, in the 2.5 extension block (`0x800`):

| Item | Change |
|---|---|
| `VERSION` | `0x0001_0007` |
| `EXT_VERSION` | 2 |
| `EXT_CAPS` | add prefetch (bit 2), sequencer input (bit 3), fault record (bit 4) |
| `POLICY` | `[9:8]` prefetch for channels 1/0; `[17:16]` sequencer input for channels 1/0; reserved bits still rejected |
| `0x820`–`0x83c` | per-channel `fetch` and `issue` cursors, queue depth in use |
| `0x880`–`0x8bf` | queue-fault record per channel (§4) |
| `0x900`–`0x9ff` | grant table, 4 entries; written only while the channel is disabled and idle |

The descriptor and CQ entry formats do not change. The host library learns
the suffix rule and the grant API. `goblindma-tool` gains a prefetch switch
for A/B runs.

## 7. Timing and placement

- Built on the `t_prog` change (2026-11-19). The event check now has a
  lookup stage.
- The descriptor queue and retire FIFO use registered MLAB reads. CHECK reads
  a registered queue head.
- Grant checks get their own pipeline stage between the port and the queue,
  with no comparison on the port's combinational path.
- New logic sits in the channel. It does not touch the `bad_map` path or the
  DDR lease.

## 8. Verification

**Model and host (first):** `goblindma_model.c` gains prefetch, the retire
FIFO and the fault record. The library suffix rule is tested against it:

- a fault at every position;
- a full CQ;
- ring wrap within a batched fetch;
- `SQ_TAIL` moved backwards or out of range while fetching (soft fault 2);
- a reset at every state.

**Engine bench (Icarus and Verilator):**

- prefetch off gives the same result as v1.5, run by the existing phases;
- prefetch on runs every existing phase again;
- new phases:
  - late H2C DDR error with *k+1* writing;
  - completion error in a batched fetch;
  - CQ full;
  - descriptor error in the middle of the queue;
  - sequencer accept and refuse at each grant check;
  - sink backpressure;
  - reset with both producers busy;
  - back-to-back events for one tag, and an event in the same cycle as a
    grant, driven directly into the engine. The 2026-11-19 `t_prog` lookup
    stage forwards both cases. Before Phase C, traffic through the edge
    produced neither, and two mutants with the forwarding removed passed
    every phase. Resolved without a new phase (§11, C1+C2 notes): prefetch
    traffic now covers the first case, and the second cannot occur.
- Each new check gets a mutation test that must fail it.

**Controller-in-the-loop duplex bench:** measures 4 KiB against §2 before
the fit.

**Fit:** timing at all corners, audit, placement review.

**Card (separate approval):**

- inspect;
- the reset trial, with prefetch off and on;
- the speed sweep, off and on;
- duplex at 4 KiB and 1 MiB;
- a fault subset: an unmapped host buffer with prefetch on, and a card page
  the DMA does not own.

## 9. Encode job protocol (design only)

A separate short spec, `docs/GOBLINDMA_ENCODE_JOBS.md`, written alongside
this build. It describes host job → sequencer → DMA, shaped by the V4L2
stateful encoder:

- independent OUTPUT and CAPTURE progress;
- valid-byte counts separate from padded DMA length;
- drain;
- stream reset.

It defines what the sequencer puts in `context`, `job` and `sequence`. No RTL
for it in Phase C.

## 10. Decisions (user, 2026-11-19: "go with your recommendations on all four")

| Question | Decision |
|---|---|
| Lease lookahead | Not in Phase C; reconsider at 2.5 step 6 (2026-11-19 later: parked in [v3](GOBLINDMA_V3.md) §2) |
| Sequencer input on the card | Add a small BAR2-driven test producer, off by default |
| Targets | Section 2 pass marks are the Phase C acceptance numbers |
| Depths | 8 queued descriptors and 4 grants per channel |

## 11. Implementation progress

### C1: fetcher, queue and stop record (RTL in simulation, 2026-11-19)

- `goblindma_channel.sv`: a fetcher (PF_IDLE/REQ/WAIT/READ/FREE) reads up
  to 8 descriptors per request into an 8-entry queue; S_QPOP takes the
  head. The mover keeps priority on the shared read port. The stop record
  is written on entry to S_STOP, S_RESET or S_FAULT. It survives the
  reset, and is cleared when the channel is next enabled.
- `goblindma_ctrl.sv`: POLICY [9:8]; CURSORS, QUEUE and STOP registers;
  EXT_VERSION 2; EXT_CAPS 0x17; VERSION 0x0001_0007.
- Prefetch off reproduces v1.5 behaviour: every existing bench phase
  passes unchanged.
- Bench: `+PREFETCH=<mask>` reruns the whole engine bench with prefetch.
  The FWAIT reset case (8a) now also accepts the fetcher's PF_WAIT. New
  stop-record checks:
  - after an invalid descriptor (status 1, nothing issued);
  - after a reset mid-H2C (issued = retired + 1);
  - the record is cleared on enable and kept while the channel is disabled.
- **Found by the prefetch runs:** completion admission in
  `goblindma_engine.sv` was registered from whatever request the channel
  held in the previous cycle. A new request could therefore be admitted on
  the previous request's size. In v1.5 the mover's requests were nearly all
  one size, so this went unseen. Prefetch issues a fetch of up to 8 rows
  followed by a 16-row data read, and that overcommitted the completion
  buffer (sim, CplD budget 200: 206/200).
  - Fix: admission counts only while the request is presented, so a new
    request waits one cycle for its own check.
  - Rejected fix: admitting against the worst-case size. It made the
    starvation case hit the 1-row fetch instead of the data read, which
    changed v1.5 behaviour.
- Script fix: the engine suite's build directory name did not include the
  CplD budget, so the CplD-200 configuration overwrote the default build,
  and the "default" batch runs actually used CplD 200. The tag now
  includes `cpld`, and the prefetch runs cover the default budget, CplH 24
  and CplD 200.
- Engine perf bench, prefetch off → on. Simulated, model DDR, no
  backpressure, MPS 128 / MRRS 512, 64 descriptors of 4 KiB (GB/s):

  | Direction | Host latency 40 | Host latency 300 |
  |---|---|---|
  | C2H | 2.75 → 3.40 | 1.62 → 3.37 |
  | H2C | 1.54 → 1.73 | 0.87 → 1.19 |

  256 KiB descriptors are unchanged (3.09 / 3.52). As section 3.3 predicts,
  H2C needs the C2 issue/release overlap; prefetch alone does not fix it.
  These are simulation numbers, not card measurements.
- **C1 fit (2026-11-19, `build/catapult-diag.blVCaq`): failed**, AFI
  setup −0.347 ns. The failing path ran from the mirrored ring
  configuration through `pf_n` (ring mask, distance to the ring end, and a
  chain of six minimums: 11 levels).
  - Fix: register the ring masks used in that calculation, and split it
    into two register stages.
  - The fetcher now launches only after two cycles in PF_IDLE.
  - Every input that can change meanwhile only makes the true batch larger:
    queue pops, retirement, SQ_TAIL moving forward, and a CQ post (which
    moves `cq_tail` and `sq_head` together).
  - Cost: two cycles per batch of up to 8 descriptors.

### C2: H2C issue/release overlap and CQ overlap (RTL in simulation, 2026-11-19)

- Active only for H2C with prefetch on (`ov`); prefetch off is unchanged
  v1.5, and C2H keeps one descriptor at a time.
- **Descriptor table:** 4 entries per channel: {line address, rows, cookie,
  irq}, indexed by a 3-bit sequence number. Three cursors walk it:
  - `r_seq`: the descriptor being released to DDR;
  - `a_seq`: the descriptor taking DDR acknowledgements (in issue order, so
    a count attributes them);
  - `p_seq`: the next CQ entry.
- Each data tag records its descriptor (`tag_seq`). The FSM returns to IDLE
  once a descriptor's reads are all issued, so CHECK and issue of the next
  descriptor overlap release and CQ of earlier ones.
- **Errors go to the earliest descriptor they hit:**
  - a DDR error belongs to `a_seq`;
  - a tag error belongs to the tag's descriptor;
  - descriptor, fetch and starvation errors belong to the newest
    descriptor.
- Release keeps writing the descriptors before the failed one, and drops
  it and everything after it. The good ones before it get their CQ
  entries. The error entry is posted after a full drain (new state
  S_DRAIN, 12), then the channel stops.
- The stop record counts every allocated descriptor without a CQ entry as
  started, except an error entry that never started.
- A reset or fault drops everything, drains, and posts nothing new; a CQ
  write already in progress finishes.
- **Bug found and fixed:** the S_RESET acknowledgement cleared the cursors,
  but later assignments in the same block undid that. A stale ack count
  then hung the first descriptor after a reset.
- **Bench changes:**
  - The DDR-line monitor allows lines in any state except STOP and RESET
    when overlap is on.
  - New phase 5c: four multi-descriptor error-ordering cases (UR in the
    second of three, DDR error on the last line of the first, UR on the
    last read of the first, an invalid third after two good). They run
    with host latency 300 and one doorbell per batch, so the error lands
    while the next descriptor is issuing. CQ results match with and
    without overlap, and the stop record's partial range is checked.
- **Mutants, all caught:**
  - drop everything on an error;
  - blame a tag error on the issuing descriptor;
  - blame a DDR error on the releasing descriptor.
- Engine perf bench, 4 KiB descriptors with prefetch and overlap
  (simulated, model DDR, MPS 128 / MRRS 512):

  | Direction | Host latency 40 | Host latency 300 |
  |---|---|---|
  | H2C | (card figure omitted) (C1: 1.73) | (card figure omitted) (C1: 1.19) |
  | C2H | (card figure omitted) | (card figure omitted) |

  The suite now guards 4 KiB at H2C ≥ 14.0 and C2H ≥ 16.0 bytes per
  cycle. These are simulation numbers, not card measurements.
- C1-fix + C2 fit (build `catapult-diag.6LxBKR`, SOF sha256
  `a16ca78e…2394`, 18 source hashes in `source.sha256` beside the build,
  checked unchanged after the fit): all clocks meet setup, hold and
  recovery. AFI setup worst +0.126 ns on the prefetch-queue write
  (`ctrl_mirror` / `sq_head` → `q[0][*]`), the old `pf_n` path is gone from
  the critical list, AFI hold worst +0.010 ns. 23,296 ALMs (13 %), 328 RAM
  blocks.
- On the card (2026-11-19, evidence
  `20261119-goblindma-c2-6LxBKR-load-run`, CONFIRMED): 16 MiB one
  direction, 4 KiB chunks, H2C (card figure omitted) with prefetch against
  1215-1217 without; C2H 3083-3094 against 1937-1945. 1 MiB unchanged
  (2839-2866 / 3473-3525). Prefetch off equals 1H2ej2, so nothing
  regressed. 4 KiB duplex (batch 4/8) 2276 / 2092-2113 against 1126 / 1617.
  The reset trial (60 rounds, prefetch on) passes. The simulation-to-card
  gap is the same ~8 % at 4 KiB as for large transfers. The tool gained
  `--no-prefetch` for this comparison.
- `t_prog` forwarding coverage (closed 2026-11-19, no new test):
  - **Checked event ahead → next event of the same tag:** with prefetch
    on, Phase C traffic now puts same-tag events back to back. A mutant
    without this forwarding fails the suite's prefetch-on random phase
    (status 2). With prefetch off it still passes, because that traffic
    never produces the case. Prefetch on is the library default and what
    the card runs.
  - **Grant in the same cycle as an event for that tag:** removing it
    changes nothing, and that is expected. A tag is granted again only
    after its last event, so legitimate traffic cannot reach this path.
    It is defensive logic, kept because removing it needs a new fit for no
    functional gain.
  - **A directed bench phase is not buildable under Verilator.** Forcing
    the engine's `ev_valid` input forces the whole collapsed net, the event
    FIFO's `rd_valid` register included. A force on the FIFO's read port
    with a constant driver stays stuck after release.

### C3: second descriptor input (RTL in simulation, 2026-11-19)

- **New blocks:**
  - `goblindma_seq_in.sv`, one per channel. It registers each offer as
    offered, then checks it over four cycles: range ends, grant read, the
    checks, the decision. One offer is checked at a time (one every five
    cycles at most). An accepted descriptor waits in a one-entry slot. The
    identity FIFO (8) and the sink FIFO (8) are `sync_fifo` in MLAB.
  - Grants: the valid bits are registers in `goblindma_ctrl` (mirrored with
    CTRL). Every grant word also goes into dual-clock M20K RAMs (one per
    channel and word; written at 125 MHz, read at 200 MHz by grant number,
    two cycles) and into a 125 MHz RAM for BAR2 readback.
  - `goblindma_seq_tp.sv` is the BAR2 test producer and test sink,
    selected by POLICY[20].
- **Port:** offer `{cookie, flags, len, card[31:0], host}` + identity +
  grant number. The port is ready only while:
  - the channel is open: enabled, valid configuration, not stopping, no
    error pending;
  - identities in flight + records queued + offers in check < 8.

  Sink space is therefore reserved when the port takes an offer.
- **Refusal:** the offer gets a sink record (status 7), and the reason and
  count are kept. Reasons:
  - 1: grant not valid;
  - 2: context or epoch differs;
  - 3: format (alignment, length, flags, a host end past 2^64, a card
    end past 4 GiB);
  - 4: host range;
  - 5: card range.

  Ends use widened arithmetic. A refusal never reaches the channel and
  never stops it.
- **Grants vs §5.2:** grants are per channel (4 each), so a grant's
  channel is its direction permission; there is no separate direction
  field. The fault-record entry for a refusal is the sink record plus the
  per-channel refusal count and last reason.
- **Channel:**
  - It alternates the host queue and the slot at descriptor boundaries.
  - Sequencer descriptors carry `src` (and `t_src` with overlap). They
    retire to the sink with the CQ status and bytes. They never move
    SQ_HEAD, never take a CQ slot and never count toward the host
    `started` count.
  - An error in one stops the channel: ERROR is set, STOP[19] is set, no
    CQ entry is written and no MSI is raised.
  - A channel reset waits for `seq_flushed`: every accepted sequencer
    descriptor not retired gets an abort record (status 6, bytes 0)
    before the acknowledgement.
- **Platform:** `pcie1_inventory_top` ties the external port idle (offer
  0, sink ready). Only the test producer can offer on this image.
- **ABI:**
  - EXT_CAPS `0x1f`, EXT_LENGTH `0x300`;
  - POLICY mask `0x0013_0301`;
  - grants at `0x900`, test producer at `0xa00`, sequencer status at
    `0xa40`.

  Details are in [GOBLINDMA_CTRL.md](GOBLINDMA_CTRL.md#phase-c-extension-registers-ext_version-2).
- **Host:** `goblindma_seq_grant`, `goblindma_set_seq`,
  `goblindma_seq_status` and `goblindma_tp_offer`. `apply_prefetch` now
  writes the sequencer bits too. The model implements the grants, the
  POLICY rule and the test producer. The selftest covers:
  - the test producer accepting with data;
  - each refusal reason;
  - an error stopping the channel with STOP[19] set;
  - an offer while stopped being cancelled;
  - recovery after a reset;
  - a host descriptor running beside the sequencer.
- **Bench phase 14** (`goblindma_engine_tb.sv`; `+no14` skips it):
  - 14a: grants and POLICY are configuration. While enabled, writes are
    refused and counted. The sequencer bit needs a grant. Readback works,
    and a misaligned base is refused.
  - 14b: 16 host and 16 sequencer descriptors per channel, interleaved,
    with random lengths. Data is checked. Each offer gets exactly one
    record with its identity echoed, in order. Host CQs are unaffected.
  - 14c: every refusal reason, including the edges (card at the grant
    end, host end past the grant, host below the base, a host end
    wrapping 2^64). The reason register is checked one by one. The channel
    stays usable.
  - 14d: with the sink held, the port takes exactly 8 offers. Host traffic
    keeps flowing, and the records arrive after release.
  - 14e: three resets with the sink held, host descriptors queued and
    sequencer descriptors accepted. Each gets one record, ok or aborted.
    Both producers work afterwards.
  - 14f: a UR in a sequencer H2C descriptor gives:
    - record status 2;
    - ERROR 2 with its cookie;
    - STOP status 2 with [19] set, kept through the reset;
    - CQ_TAIL unmoved;
    - no offer taken while stopped.
  - 14g: the BAR2 test producer through POLICY[20]. The external port is
    not ready while it is selected. The record fields, GO counts and data
    are checked, plus a refusal on a wrong epoch. The external sink sees
    nothing.
- **Bench fixes:**
  - A `fork` of two automatic offer tasks crashed the Verilator binary
    (segfault). The offers now run one after the other.
  - Verilator kept an automatic queue's contents across task calls. It
    is now cleared explicitly.
- **First fit (build `catapult-diag.qVIWyc`, not for loading):** setup
  fails, worst -1.405 ns on the AFI clock (board_clk125 -0.360 ns).
  GoblinDMA grew from 9.7k to 16.6k ALMs, against an estimate of 1.5-3k:
  - ctrl went from 2.2k to 6.2k: the 1,488-bit grant table was held in
    125 MHz registers and copied again through the word mirror;
  - two `seq_in` added 2.6k: both FIFOs and three wide check stages were
    registers.

  Nearly all failing paths (39k of the 40k listed) ran from the grant
  select (test producer and mirror outputs) through the 4:1 × 186-bit
  grant mux into `c1_g`. The prefetch-queue paths at +0.126 ns in 6LxBKR
  went just negative. The fix restructured storage,
  with the ABI unchanged: grants in RAM, the offer registered raw, FIFOs
  in MLAB, and a local registered copy of the test-producer select in
  `goblindma_top`. No seed sweep.
- **Second fit (`catapult-diag.VVWmHv`, not for loading):** 26,818 ALMs
  (6LxBKR 23,296; qVIWyc 29.9k), so the restructure halved C3's cost to
  +3.5k. Setup −3.611 ns AFI, −0.276 ns board_clk125:
  - word 0 of the grants (4 x 8-bit ctx) was not inferred as RAM and stayed
    as registers, an unsynchronised 125 → 200 MHz path. Fix: ctx crosses in
    the control mirror with the valid bits; words 1-7 stay in RAM;
  - the prefetch-queue write enable (2,072 bits) depended on `fetch_ok`
    (16-bit comparators from `sq_head`, `fcur` and the mirror). Fix: the
    rare starved record is written a cycle later (`st_pend`);
  - the BAR2 read address `q_addr + 4 * q_i` fed the read mux. Fix:
    `cur_addr` is a register stepped with `q_i`;
  - Quartus warning 10027 on the `{ch, g}` grant index: rewritten as an
    explicit 3-bit index (a truncation would make channel 1 read channel 0's
    grants; simulators cannot show it).
- **Third fit (`catapult-diag.E1rJdO`, not for loading):** board_clk125 and
  all the above now pass. Setup −0.501 ns AFI:
  - synthesis folded the channel's `free_tag` register into the address
    register of the 32 x 5 `t_rows` RAM, putting the tag selection
    (`o_rd` → `ofifo` → mux) in front of the RAM address setup. Unchanged
    since 6LxBKR, where it passed. Fix: `t_rows` and `t_cplh` are
    `ramstyle = "logic"`;
  - `p_seq` → `h_live` (new in C3) → `issue_idx` fed the status mirror,
    whose 1,250-bit change compare drives every held bit's enable. Fix:
    `issue_idx` (a diagnostic) is registered.
- **Fourth fit (c3d, build `XZQhSD`): passed.** Every corner passes; worst
  setup +0.010 ns; no critical warnings; sources unchanged during the fit.
  Area: 26,898 ALMs (16 %; `6LxBKR` 23,296, so C3 costs about +3.6k), 341
  of 2,014 RAM blocks (17 %), 1 DSP. A DMA engine has no arithmetic for the
  DSPs, so the idle DSPs are expected here; the binding resource for the
  card is the encoder's logic (see v3 "why parked").
- **On the card (2026-11-19, CONFIRMED):** loaded with a volatile JTAG
  load. The reset trial and `--seq-live` pass, and the rates equal
  `6LxBKR`: 4 KiB (card figure omitted), duplex 4 KiB 2287-2305 /
  (card figure omitted). The first `--seq-live` run found a model error, not a
  card fault. An offer to a stopped channel stays pending in the RTL until
  a reset cancels it; the host model cancelled it at once. The model, the
  `goblindma_tp_offer` documentation and the tool now follow the RTL.
  Session: `<archive>`.
- **Card test:** `goblindma-tool --seq-live BDF [ROUNDS]`:
  - grants on channel 0 slot 0 and channel 1 slot 3 with different context
    and epoch, so a wrong-channel or wrong-slot grant read is refused;
  - ROUNDS x 4 KiB per channel through the test producer, C2H data checked
    against what H2C wrote;
  - all five refusal reasons and a context mismatch on both channels;
  - a host descriptor alongside;
  - a sequencer error (an unowned page inside a wide grant) stopping
    channel 0 without a CQ entry, then a reset.

  `--seq-model` runs the same sequence against the software model and is
  part of `scripts/test-libgoblindma.sh`.
- **Suite (2026-11-19, `sim-goblindma-engine.sh` with phase 14; run
  again after the restructure):**
  everything passes:
  - all five PCIe configurations;
  - batching 4/8, 1/0 and 128/255;
  - the six prefetch runs;
  - real DDR (two configurations, prefetch with batching, batching 4/8
    and 16/2).

  The host selftest passes, including the new sequencer section.
- **Mutants, all caught** (each fails the check aimed at it):
  - drop the host-range check;
  - drop the epoch check;
  - drop the card-range check;
  - drop the sink reservation (the port takes 12 with the sink held);
  - acknowledge a reset without `seq_flushed` (a record is missing);
  - sequencer retirement moving SQ_HEAD, both with overlap (prefetch 3)
    and without (prefetch 0).


# GoblinDMA 2.5 proposal — 2026-11-16

**Adopted 2026-11-18** as the second half of the [GoblinDMA plan (v1.5 + 2.5)](GOBLINDMA_PLAN.md). The text below is the 2026-11-16 proposal; where it says v2/rev 2 are parked, they are now superseded.

**INFERRED recommendation:** retain v1.5's ownership and recovery contract; replace line-by-line direction arbitration with buffered, bounded direction batches across the shared DDR service. Add reason counters before changing the datapath. The duplex collapse is **CONFIRMED on 0CzORQ**; turnaround is the leading, quantitatively supported explanation, **not yet a confirmed physical root cause**.

**UNVERIFIED proposal, not implementation:** target 4.0 GB/s in each direction with at least 0.97 GB/s of concurrent encoder traffic. The conditional model predicts 4.11–4.66 GB/s each. Until measured memory capacity justifies that profile, budget 2.4 GB/s each, 1.024 GB/s for the encoder, 0.256 GB/s for other normal memory clients, and 0.320 GB/s margin against the existing 6.4 GB/s planning capacity. These are decimal GB/s; descriptors and storage use binary KiB/MiB.

**CONFIRMED scope of this work:** review, bounded text research and read-only calculations only. No hardware access, new simulation, Quartus build, programming, production-source change or existing-document update. v2/rev 2 remain parked; this proposal does not change the encoder's current scope. Whole-card obligations in [NEXT_STEPS](../LIMITATIONS.md) and [APPLICATION_PLATFORM](https://github.com/h4rm0n1c/x930613-board-reference/blob/main/docs/APPLICATION_PLATFORM.md), including leases, ECC, management, QSFP and recovery, remain acceptance requirements.

## 1. Evidence and provenance

**CONFIRMED review method:** root instructions and applicable skills were read, Graphify queries preceded source exploration, and the initial dirty tree was recorded. Current state came from [STATUS](../VALIDATION.md), followed by the whole-card acceptance matrix. Evidence labels below distinguish source observations and saved simulations from card measurements. `UNVERIFIED requirement` means a proposed normative behavior, not a claim that it exists.

| Evidence | Verified content and boundary |
| --- | --- |
| **CONFIRMED, saved card logs:** `<archive>` | All 12 records report success; 16 MiB each direction, 524,288 total accepted 64-byte lines, 8,192 lease lookups. Three repetitions of each descriptor/placement combination. |
| **CONFIRMED, saved card logs:** `.../20261116-goblindma-0CzORQ-ddr-stall-split/split.txt` | All 12 records report success; three repetitions of four descriptor sizes. Parsed each directional counter section separately, avoiding duplicate throughput/counter field names. |
| **CONFIRMED, saved card logs:** `.../20261115-goblindma-v15-0CzORQ-load-run/speed.txt` | 36 successful sweep records, grouped by both transfer length and descriptor size. For 16 MiB transfers, medians are H2C 1221.6 / C2H 1956.0 MB/s at 4 KiB descriptors and 2850.2 / 3495.6 at 16 MiB descriptors. Mixing shorter transfers into those groups changes the medians and is not a like-for-like comparison. |
| **CONFIRMED, source identity:** `build/catapult-diag.0CzORQ/SOURCE_MANIFEST.txt` | Current engine, channel, lease adapter, DDR fast path and EMIF command-stage hashes all match their recorded build hashes. This establishes those five source identities, not a clean Git-revision identity for the entire saved SOF. |
| **CONFIRMED, build reference:** `build/catapult-diag.0CzORQ/project/catapult_diag.qsf` | References `build/ddr3-bist.SaBxbn/generated/synthesis/system.qip`; generated controller parameters and timing equations below were read there. No regeneration performed. |
| **CONFIRMED, retained simulation output; physical interpretation INFERRED:** `build/goblindma-v2-rev2/trk-sim/ctl-results.txt` and `duplex-sim/RESULTS.txt` | Controller-only and composed engine simulations already exist. They omit the physical DRAM/PHY behavior; this work read them, did not rerun them. |

**CONFIRMED reproducibility:** calculate.py (not published: private build output, regenerable working data) independently reads these logs, checks record counts/results, common-interval throughput, line/lease counts, source hashes and timing/budget arithmetic. calculations.json (not published: private build output, regenerable working data) contains full results and SHA-256 hashes. Evidence log hashes, in table order, are `b0252ab45acfaa260b6533dd95875f490d3eecd341246514978ab31bf12f9c11`, `a7508cf4fd46f61ae7724ad506f31ee9736b58acb1c81581fc20a1bb43666865`, and `1c3c0671e4b3803cbf874cdf3ce4076ba3d91515a2bef0956ba2865db56513b0`.

### 1.1 What the duplex logs actually establish

**CONFIRMED, medians of three saved card runs per row:**

| Descriptor / placement | H2C MB/s | C2H MB/s | Aggregate MB/s over common interval | Active AFI cycles / accepted line | Fast-path / line-port stall |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 KiB / other bank | 741.8 | 823.4 | 1483.5 | 8.269 | 99.44% |
| 4 KiB / same bank | 740.2 | 824.5 | 1480.3 | 8.280 | 99.42% |
| 1 MiB / other bank | 1039.4 | 1039.4 | 2078.8 | 6.137 | 99.42% |
| 1 MiB / same bank | 831.1 | 831.0 | 1661.9 | 7.670 | 99.62% |

**CONFIRMED, host source:** `host/linux/libgoblindma/goblindma-tool.c:duplex()` starts both timers together but records each channel's finish separately. Its aggregate is `2*bytes / max(h2c_time,c2h_time)`. Thus 741.8 + 823.4 is not the common-interval aggregate. **UNKNOWN:** throughput during only the interval when both channels are busy; those endpoints are not separately sampled. Future tests must record that interval.

**CONFIRMED, log setup and generated address mapping:** the other-bank buffer starts at A + 16 MiB + 32 KiB; same-bank starts at A + 16 MiB. DDR line address bits `[9:7]` select bank, `[25:10]` row, `[6:0]` the 64-byte position within an 8 KiB row. **INFERRED:** these labels describe relative starting placement, not a promise that streams stay synchronized to particular banks. Both directions share one rank and its data bus. Bank-aware placement reduces row conflicts; it cannot make that bus physically full duplex.

### 1.2 Single-direction stalls

**CONFIRMED, 16 MiB descriptor medians in the stall-split logs:** H2C loses 27.053 line-port stall cycles per 4 KiB page, with 19.908 at the fast path and a per-run difference median of 7.134. C2H gives 22.379, 16.038 and 6.326. Active cycles per line are 4.452 and 3.613 respectively. These are not additional throughput penalties to subtract again from measured throughput.

**INFERRED:** H2C's roughly 285 active cycles/page versus the no-DDR-stall model's 256 leaves about 29 cycles; the measured 27 accounts for approximately 93% using these rounded figures (the earlier brief quotes about 89% with its model comparison). The exact percentage depends on the reference configuration. The reliable conclusion is that the measured stalls explain most of the H2C shortfall. **UNKNOWN:** exclusive attribution of those cycles. The two counters sample different pipeline stages, so their subtraction is an estimate, not an exclusive lease-latency counter. Some retained simulations even show negative directional differences because stage ownership differs. 2.5 needs causal counters at each stage.

## 2. Review of the designs

### 2.1 v1: a useful working transport, incomplete lifecycle and budget

**CONFIRMED, source/review:** [SPEC](GOBLINDMA_SPEC.md), [ENGINE](GOBLINDMA_ENGINE.md), [EDGE](GOBLINDMA_EDGE.md), [CTRL](GOBLINDMA_CTRL.md), [HOST](GOBLINDMA_HOST.md) and [PLATFORM](GOBLINDMA_PLATFORM.md) establish the thin 250 MHz HIP edge, 200 MHz engine, 125 MHz control, explicit TLP framing, 32 tags, host rings and a leased DDR line interface. [The first review](GOBLINDMA_REVIEW.md) and [November 15 review](GOBLINDMA_REVIEW_2026-11-15.md) record the defects and subsequent fixes. Those choices made a useful, compact, debuggable transport; the working successor reaches 2.85/3.50 GB/s on this card.

**CONFIRMED, source and review:** its datapath serializes descriptor fetch, data and completion; H2C line supply is sparse, C2H had staging bubbles, and arbitration changes owner after each accepted line when both channels offer work. Critical lifecycle defects included premature/unacknowledged reset, quarantine loss, inadequate CQ validation and ignored unmap failure. The behavioral-DDR bench did not initially exercise the real lease/fault chain.

**INFERRED judgment:** retain the clock partition, protocol checks and one memory authority. Reject v1's reset contract and the assumption that independent one-way tests establish duplex efficiency. The 4 KiB versus large-descriptor gap exposes descriptor overhead; the new duplex evidence exposes a separate shared-memory scheduling problem. Faster PCIe packet assembly alone cannot solve the latter.

### 2.2 v1.5: the baseline to preserve, not the complete plan

**CONFIRMED, source contract:** [V1_5_PLAN](GOBLINDMA_V1_5_PLAN.md) and the superseding v1.5 section of [CTRL](GOBLINDMA_CTRL.md) add acknowledged reset generations, sticky faults, quarantine across soft reset, wide address-overflow checks, configuration/doorbell validation, completion accounting and mapping-lifetime rules. Source and tests cover late completions, UR/CA, CQ full, DDR backpressure/errors and reset drain. The existing system bench has a `GOBLINDMA_TB_REAL_DDR` composition through the actual lease, fast path, memory service and fault manager.

**CONFIRMED, retained history in STATUS:** earlier reset trials exposed a C2H offered-read drain defect. **CONFIRMED, independently read saved `20261115-goblindma-v15-0CzORQ-load-run/trial.txt`:** 60 rounds, 7,560 submitted, 4,359 completed, 3,201 aborted, 20 resets of each type, zero faults/quarantined tags, verification passed. **UNKNOWN:** production crash reclamation and every FLR/link-loss corner; those are not established by that test. Phase C prefetch/sequencer and the production driver must not be described as already completed merely because they appear in the v1.5 plan.

**INFERRED judgment:** v1.5 is the correct migration base. Its safety improvements did not remove serial descriptor costs or the shared-DDR bottleneck. Keep its failure behavior even where that means refusing reset acknowledgment and retaining mappings. Do not trade correctness for enough buffers to hide the symptom.

### 2.3 v2 first pass: good bandwidth arithmetic, wrong shared-resource scope

**CONFIRMED, design/model document:** [V2_DESIGN](GOBLINDMA_V2_DESIGN.md) introduces a 512-bit AFI datapath, larger reorder/line storage and descriptor prefetch. Its reported comparison covers 28 v1 simulation configurations, worst residual 2.7%. **INFERRED:** these are useful architectural methods, not card results for v2.

**CONFIRMED, document omissions:** the first pass inherits v1 reset semantics, uses an empirical 38-cycle/page DDR penalty, does not establish duplex contention, and allocates counters at addresses subsequently occupied by v1.5. **INFERRED judgment:** its single-direction ceilings remain useful bounds, but its model agreement does not validate shared-memory scheduling, fault handling or encoder coexistence. There is no fitted or card-tested v2 implementation to review as successful hardware.

### 2.4 v2 rev 2: most of the right design, still conditional

**CONFIRMED, proposal/history:** [V2_BRIEF](GOBLINDMA_V2_BRIEF.md) and [V2_DESIGN_REV2](GOBLINDMA_V2_DESIGN_REV2.md) already propose 64-line direction turns, next-page lease lookahead, fetch/issue/retire cursors, a second descriptor producer and v1.5 reset propagation. Rev 2 reads the actual controller and introduces refresh plus DQS tracking. These are prior repository work, not new inventions in 2.5.

**INFERRED, retained simulation:** its small first increment uses four-line turns and an eight-cycle idle limit on the existing sparse engine: about 2.35/2.36 GB/s for large descriptors and 1.16/1.64 for 4 KiB. A blind 64-line change was worse in that engine. This is evidence for staging the change, not for putting 64 into the old arbiter and expecting the final design's performance.

**CONFIRMED, model limitations documented by rev 2:** the card comparison remains 18–23% optimistic for same-bank 1 MiB traffic. A different inferred host latency, 0.67 instead of 0.80 microseconds, improves one comparison while worsening another. Completion size, read latency and real DRAM effects remain incompletely observed. **INFERRED judgment:** retain the model as a hypothesis generator; do not present its 5.39/5.39 GB/s as a reserved, whole-card guarantee.

**CONFIRMED/INFERRED review findings carried into 2.5:** v1.5 `FEATURES[11:8]` is the usable MSI-vector count, so rev 2's proposed feature bit 8 would collide. A snapshot acknowledged in several clock domains is coherent per domain, not physically simultaneous. A multi-cycle packet push requires reserved space and a commit boundary; a claim that partial pushes cannot exist is insufficient. Summing downstream queue depths does not prove that a local response FIFO can never overflow. A wrapping epoch is not a substitute for transport drain. Each of these receives an explicit contract below.

## 3. What Intel's platform and the retained corpus tell us

### 3.1 Vendor PCIe example versus this platform

**CONFIRMED, installed sources and retained audit:** Quartus 25.1 includes `ip/altera/altera_pcie/altera_pcie_hip_256_avmm/example_design/sv/pcie_de_ep_dma_g3x8.qsys` and its integrated variant. [The native Gen3 audit](ENGINEERING_2026-11-04_AV1_DDR_DMA_GEN2_X8_TRIAL.md) records 256-bit, burst-capable read/write masters, a 160-bit command and 32-bit status stream per direction, and demo on-chip RAM. `dma_control` and `altpcieav_256_app` are soft logic around the hard HIP, not a proven high-efficiency DDR platform scheduler.


**CONFIRMED, retained timing reports summarized in [LEAN_DMA](LEAN_DMA.md) and [PCIE_PARTITION_LOCK](PCIE_PARTITION_LOCK.md):** Intel's soft AVMM DMA dominated the failed 250 MHz paths (197 of the worst 200 paths in one seed; 16 of 21 failing paths in a later split). **INFERRED decision:** reuse vendor HIP framing, transceiver configuration and memory timing references; do not restore the AVMM DMA as the proposed cure. Its separate engines/burst interfaces do not answer the DDR turn problem and bring back a demonstrated timing problem.

### 3.2 Community evidence


**COMMUNITY-CONFIRMED, archived reference only:** the Storey Peak reference Qsys declares EMIF 19.1; community factory images and board projects are not dumps or measurements from our card. CORPUS (not published: private source-corpus inventory (local paths); sources are cited in evidence/external-acquisitions.tsv) records their provenance and limitations. **CONFIRMED, existing local references:** `<corpus>/repos/verilog-pcie/` is pinned to `25156a9a162c41c60f11f41590c7d006d015ae5a`; RIFFA to `326c7105ca3f62e6312ca1c92681c057a2ae769c`. Their notices stay with the original files. No code is copied into this proposal and no new external corpus is downloaded.


### 3.3 Our actual UniPHY/HPC II configuration

**CONFIRMED, generated source referenced by 0CzORQ:** `system_ddr3_mem_c0.v`, `alt_mem_ddrx_timing_param.v`, `alt_mem_ddrx_controller_st_top.v` and `alt_mem_ddrx_sideband.v` under `build/ddr3-bist.SaBxbn/generated/synthesis/submodules/` establish the following. Parameter names in Qsys are not a substitute for checking the generated instance.

| Setting | Value / implication |
| --- | --- |
| **CONFIRMED source:** data and rate | 72 physical bits, 64 payload bits plus ECC; BL8; 512-bit AFI at 200 MHz, DDR clock 800 MHz, quarter-rate ratio 4. Payload peak 12.8 GB/s is **INFERRED arithmetic**, not measured sustained bandwidth. |
| **CONFIRMED source:** geometry | One rank, eight banks, 16 row and 10 column bits. Row/bank/column address order; bank interleave occurs every 8 KiB of sequential payload. |
| **CONFIRMED source:** scheduling | Lookahead depth 4, transaction-bank pointers 4, `CFG_REORDER_DATA=0`, burst merge disabled, starvation limit 10. `CFG_DATA_REORDERING_TYPE=INTER_BANK` exists but its feature is disabled by the enable bit. Lookahead/bank preparation must not be confused with enabled read/write data reordering. |
| **CONFIRMED source:** capacity | Maximum pending read/write commands 32/16; read/write buffer address widths 7/6. These vendor-internal capacities do not enlarge an external response FIFO's safe credit limit. |
| **CONFIRMED source:** reliability | ECC and auto-correction enabled; DQS tracking enabled; efficiency monitor disabled. Keep calibration, ECC handling, refresh and retirement semantics from [DDR_RELIABILITY](https://github.com/h4rm0n1c/x930613-board-reference/blob/main/docs/DDR_RELIABILITY.md) and [CONFIGURATION_AND_DDR](https://github.com/h4rm0n1c/x930613-board-reference/blob/main/docs/CONFIGURATION_AND_DDR.md). |
| **CONFIRMED source:** timings in DDR clock cycles | CL 11, CWL 8, tWTR 6, tRCD 11, tRP 11, tRAS 30, tRC 41, tWR 12, tRRD 5, tFAW 24; tREFI 6240, tRFC 208. Direction OCT margins 2 and 3 DDR cycles, rounded into AFI cycles by the controller. |

**CONFIRMED, vendor documentation; applicability INFERRED:** Intel's [EMIF design guidelines](https://www.intel.com/programmable/technical-pdfs/683385.pdf) describe lookahead and starvation controls; the [HPC II controller description](https://www.intel.com/programmable/technical-pdfs/683841.pdf) describes reordering to reduce row and read/write switching costs. **UNVERIFIED alternative:** enable data reordering or increase lookahead in a separately generated, offline comparison. That changes ordering and fault assumptions and requires checking returned-data order, fence semantics, timing and ECC association. It is not a prerequisite or an assumed free gain in 2.5. Do not patch generated vendor binaries or reduce refresh/tracking to meet this proposal.

## 4. Root-cause analysis and a falsifiable test

### 4.1 Turnaround arithmetic

**CONFIRMED, matching engine source:** at `goblindma_engine.sv`'s DDR arbiter, `l_pick = cl_valid[1] && (!cl_valid[0] || !l_last)` and `l_last` updates on acceptance. When both channels continuously offer a line, directions alternate after every accepted 64-byte line. **UNKNOWN on the card:** actual switch frequency; sparse production and downstream stalls can break that alternation.

**INFERRED from generated timing equations:** one DDR CK is 1.25 ns; one AFI cycle is 5 ns. A BL8 burst transfers 64 payload bytes in four DDR CK, or one AFI cycle. The generated DDR3 formulas give nominal command spacings:

```
R -> W: CL - CWL + BL/2 + 2 = 11 - 8 + 4 + 2 = 9 CK = 11.25 ns
W -> R: CWL + BL/2 + max(tWTR,4) = 8 + 4 + 6 = 18 CK = 22.50 ns
```

**INFERRED with this controller's rounding and OCT settings:** `ceil(9/4)+ceil(2/4)=4` AFI cycles for R→W; `ceil(18/4)+ceil(3/4)=6` for W→R. Average spacing is five AFI cycles per line, 25 ns. The incremental switch penalty above a same-direction one-cycle burst is four AFI cycles, 20 ns per switch on average. Confusing tWTR alone with the complete command spacing misses write latency, the burst itself, read-to-write timing and controller margins.

**INFERRED capacity bounds:** using the unrounded timings alone gives `128 B / (27*1.25 ns) = 3.793 GB/s` aggregate. Using generated-controller spacing gives `12.8/5 = 2.560 GB/s`. The retained controller simulation's 133 blocked AFI cycles per 1560-cycle refresh interval gives `2.560*(1-133/1560) = 2.342 GB/s`, or **1.171 GB/s per direction**. This periodic utilization approximation is not a PHY simulation.

**CONFIRMED, saved measurements; comparison INFERRED:** other-bank large-descriptor runs are 1.003–1.097 GB/s each, median 1.039. The median aggregate is 11.2% below the 2.342 GB/s approximation; observed wall time is 6.157 AFI cycles/line versus predicted 5.466. About 0.69 cycles/line remain unexplained by that simple model. Same-bank median is another 20.1% lower than other-bank, with 7.702 wall cycles/line. tRP/tRCD and repeated row conflicts plausibly contribute, but stream drift prevents assigning a fixed same-bank penalty without traces.

**INFERRED verdict:** the hypothesis survives the quantitative test and is the leading explanation for the large-descriptor collapse. It is not confirmed as the sole cause, and a tWTR-only calculation is inadequate. At 4 KiB the observed 1.484 GB/s common aggregate is much worse than the saturated-alternation bound, while placement barely matters. Descriptor synchronization, sparse H2C supply and shared packet/control scheduling must remain in the explanation. Existing controller-in-the-loop simulations reproduce part of this, with the documented same-bank residual still open.

### 4.2 Refresh, leases and other candidates

**CONFIRMED source; durations INFERRED:** raw refresh occupies `208/6240 = 3.33%` of DDR time. The generated sideband uses `SAMPLE_EVERY_N_RFSH=0` and schedules DQS tracking after refresh; retained simulations show roughly 130–135 blocked AFI cycles per 1560, about 8.5% combined. This supports refresh/tracking as a major source of single-direction fast-path stalls. **UNKNOWN:** the corresponding exclusive physical-card breakdown. The encoder budget's approximate 3% refresh/tracking allowance must not be used to dismiss the additional modeled tracking cost.

**INFERRED:** a lease lookup per 4 KiB explains much of the 7.1-cycle adapter estimate. Duplex stalls are 99.4–99.6% at the downstream fast-path boundary, so optimizing leases alone cannot plausibly cure the several-fold duplex collapse. Counters at that boundary still cannot distinguish controller turn timers, queue fullness, refresh or response-credit blockage.

**UNKNOWN alternatives to retain:** completion-size/latency distribution, RX packet gaps and HIP flow control, local read-response credits, DDR command staging, row-conflict frequency, encoder/management interference and the physical tracker duration distribution. Correct payloads rule out corruption in these runs, not performance faults or untested recovery faults.

### 4.3 Cheapest discriminating measurement

**UNVERIFIED requirement, first future increment:** instrument v1.5 before widening it. This proposal authorizes no build or card access. In a separately approved future image, retain the original datapath and count:

1. **UNVERIFIED counters:** accepted R/W lines, actual direction changes, batch-length histogram, bank change/same-bank-other-row at the accepted command boundary, and upstream offered-but-unaccepted lines by direction. Record both engine and EMIF boundaries; their schedules can differ.
2. **UNVERIFIED counters:** per-layer exclusive wait reasons: lease miss/lookup, admission/retirement barrier, registered command-stage full, response-credit exhaustion, downstream EMIF wait, and idle/no work. Each layer must reconcile `offered = accepted + waiting`; use a documented priority encoder for overlapping reasons and separate raw overlap counters. Never add counters from different layers as if disjoint.
3. **UNVERIFIED counters:** registered observation of controller refresh, tracking request/busy/done, R→W/W→R timer blockage, row activation/precharge constraints and queue-full reasons. Use existing visible signals where available; a debug instrumentation variant of generated source is a separate reviewed source artifact, not a binary patch. If internal reasons cannot be exported safely, label EMIF wait opaque and correlate its burst histogram with refresh/tracking events.
4. **UNVERIFIED counters:** H2C occupancy, read credits, TX occupancy, descriptor starvation, completion payload-size and latency histograms, both-channels-busy cycles, and service/management consumption. Capture timestamps and first fault before clearing anything.

**UNVERIFIED experiment:** compare batch 1 versus 4 with idle limit 8, then 8/16 where supply permits, using the same bitstream configuration if safe disabled-only controls are provided. Repeat both placements and 4 KiB/1 MiB descriptors with common-interval sampling. The existing engine is not expected to sustain 64-line turns.

**INFERRED decision rule:** near one switch/line plus corresponding timer waits, followed by fewer waits and improved throughput when accepted batches lengthen, supports causality. Low switch density with unchanged performance after batching refutes turnaround as the dominant cause. If savings in measured turn-wait cycles fail to explain throughput changes, investigate no-work gaps, row waits and credits before expanding the datapath. A difference-in-differences comparison against the single-direction control separates batch overhead from duplex benefit.

## 5. GoblinDMA 2.5 specification

### 5.1 Architecture and ownership

**UNVERIFIED requirements:**

1. Keep the registered 250 MHz Avalon-ST edge and protocol/credit handling; run the 512-bit payload engine, reorder retirement and DDR scheduling at 200 MHz AFI; keep MMIO control at 125 MHz.
2. Decouple PCIe and DDR with bounded H2C ready-line storage and C2H response/TX queues. Fetch descriptors ahead with separate fetch, issue and retire cursors; reserve completion capacity before accepting work.
3. Place one direction scheduler at the convergence of normal DMA and encoder DDR clients, after per-client lease qualification. Group compatible ready commands by direction; preserve each client's order and operation identity. A DMA-only arbiter cannot protect its batches from an alternating encoder upstream of the EMIF.
4. Preserve one page authority and generation-checked current/next-page leases. Carry source, context, epoch, job, sequence and completion sink through every stage. Host and sequencer have separate completion accounting.
5. Preserve ordered completion, quarantine, reset drain and ECC/fault containment; add reason counters and reserved encoder service. Emergency memory-health actions stop new work and drain accepted traffic rather than bypassing ownership checks.

**UNVERIFIED interface contract:** preserve HIP Avalon-ST 256-bit semantics, the 32-byte host descriptor and 16-byte CQ entry, and the 64-byte DDR line payload. Ready/valid transfers occur only on the active domain's clock; an offered command and its identity remain stable until accepted. The scheduler latches a selected head while stalled. Reads return data plus correlated error to their originating client; accepted writes retain an owner until the existing write-result/error contract completes. Control CDC uses acknowledged requests and stable bundled snapshots, not live multi-bit sampling.

**UNVERIFIED lease contract:** look ahead only to the next authorized page; a hint never grants access. A miss or revoked generation blocks issue. Current/next leases are invalidated on the existing flush/retirement boundary. No speculative line reaches DDR without admission. Fences, page retirement and read-after-write dependencies block reordering across their boundary; bank preference operates only among independently eligible queue heads.

### 5.2 Direction batches and bank-aware placement

**UNVERIFIED policy defaults for the fully buffered engine:** maximum 64 accepted lines per direction (4 KiB), configurable 1–128. Maintain per-client/direction queues and choose an eligible same-direction head using bounded deficit service; use an open-row/bank hint only as a tie-break after age and reserved-service obligations. Do not reorder within a descriptor or merge different ownership identities into an untraceable burst.

**UNVERIFIED switching rules:** count accepted lines, not elapsed cycles or offered lines. Switch at batch limit when the peer is eligible; immediately continue the same direction if no peer can run. If the owner becomes empty or lacks credits, switch after at most two AFI cycles in the fully buffered profile. The interim sparse-v1.5 profile uses four lines/eight cycles. Do not wait for 64 lines to accumulate. A single ready command can start a batch; occupancy of at least 16 H2C lines is a preference, not an admission requirement.

**UNVERIFIED fairness contract:** a continuously eligible peer must be selected within 256 *service-opportunity* AFI cycles or at the next batch boundary, whichever comes first. Time blocked by refresh, tracking, command backpressure, mandatory fault drain or the peer's own missing credit is separately counted; therefore this is not an unconditional 1.28-microsecond wall-time promise. Expose oldest age, longest denial and exception counts. A pending accepted/stalled command cannot be withdrawn to meet an age deadline.

**UNVERIFIED pressure policy:** H2C FIFO depth 128 lines, high/low marks 96/32; high water makes writes urgent at the next safe boundary, but never overrides read-response capacity or the age bound. Reserve one local response slot for every issued read before acceptance. Return that credit only when the response leaves that FIFO into separately reserved storage. Limit outstanding reads to the proven local 256-line response capacity (less any explicitly reserved margin), not 256 plus downstream capacity. Long tracking or host stalls apply backpressure; they must never cause data loss or fabricated completion.

**INFERRED placement policy:** different starting banks and independent row windows are useful defaults for duplex buffers. Sweep relative offsets in 8 KiB increments across all eight banks during qualification. The existing 32 KiB skew is one test point. Sequential streams still traverse banks; the scheduler must work for same-bank buffers, fragmented pages and adversarial row conflicts without relying on allocator luck.

### 5.3 Encoder and whole-card bandwidth reservation

**INFERRED planning input, not a measured encoder stream:** [AV1 BUDGET, DDR traffic per frame](https://github.com/h4rm0n1c/fpga-av1-encoder-research/blob/main/applications/av1/BUDGET.md) estimates 16.2 MB/frame at 60 fps, about 0.97 GB/s. It includes approximately 3.11 MB/frame of host frame ingest, about 0.187 GB/s. Internal encoder traffic excluding ingest is therefore about 0.78 GB/s. This distinction prevents silently counting the same DDR write twice.

**UNVERIFIED conservative allocation:** reserve the full 1.024 GB/s for encoder traffic, even if the DMA benchmark additionally counts frame ingest. Reserve 0.256 GB/s for other normal memory clients. Unused reservations are borrowable. For product accounting with identified streams, charge frame ingest once to the encoder reservation; synthetic independent DMA plus the full reservation is the stronger stress test. Do not advertise the 0.97 as physical-card validation.

**UNVERIFIED service implementation:** use a 2000-AFI-cycle accounting epoch (10 microseconds), with 160 encoder lines and 40 other-client lines credited per epoch. Bound carried deficit to two epochs; group these commands with the current direction where possible. Guarantee these long-run rates only when queues are eligible and the measured healthy-controller service capacity meets the profile; expose reservation shortfall and longest service gap. Scheduling checks must cover bursty demand and deadline latency, not merely average GB/s. Mandatory retirement/calibration/fault actions have safety priority and can invalidate performance guarantees, with visible status.

**INFERRED budget arithmetic:** the conservative profile consumes `2*2.4 + 1.024 + 0.256 = 6.080 GB/s`; 0.320 remains against the existing 6.4 GB/s sustainable planning assumption. The higher profile requires measured aggregate useful service of at least roughly 9.45 GB/s to deliver 4.0 GB/s each after the model's 2% margin. Neither profile establishes encoder latency suitability until a representative trace is tested.

### 5.4 Storage and resource budget

**UNVERIFIED sizing estimates:** width/port geometry matters; dividing bit count by 20 Kbits undercounts many wide shallow memories. Use registered M20K outputs and separately pipelined selects. The following is a planning envelope, not a Quartus utilization result.

| Structure | Payload capacity | Estimated M20Ks / constraint |
| --- | ---: | --- |
| **INFERRED:** H2C reorder, 64 slots of 512 bytes | 32 KiB | 14 for two 256-bit banks; slot validity/metadata separate. Keep 32 wire tags, decouple buffered completed slots from tag allocation. |
| **INFERRED:** H2C ready-line FIFO | 128 × 64 B = 8 KiB | Up to 13 with a simple 512-bit-wide shallow implementation; optimize only after mapping/port verification. |
| **INFERRED:** C2H TX line storage | 512 × 64 B = 32 KiB | About 13 before sideband/CDC overhead. |
| **INFERRED:** DDR response storage | 256 × 64 B = 16 KiB | About 13; reuse existing service storage if ownership/credits permit, rather than allocate it twice. |
| **INFERRED:** descriptor queues, identities, fault records, counters | 16 prefetched descriptors per channel initially | Budget another 8–12 blocks including implementation overhead; exact mapping UNKNOWN. |
| **INFERRED:** combined slice | 88 KiB payload plus metadata | Approximately 61–65 blocks; reserve up to 72 pending synthesis. This includes response storage, excludes unrelated platform/encoder RAM, and is not an incremental count over the existing image. |

**INFERRED buffering rationale:** a 64-line competing turn plus roughly 133 refresh/tracking cycles is around 197 AFI cycles before other overhead; at 6.4 GB/s that is about 99 lines of demand. A 128-line ready buffer can cover that example; larger C2H storage tolerates packet scheduling variation. **UNKNOWN:** maximum physical tracking outage. Any finite buffer eventually backpressures; the correctness proof must cover that case, including storage already occupied when the outage begins.

**UNVERIFIED timing requirements:** follow [DESIGN_RULES](DESIGN_RULES.md) and [TIMING_AUDIT](TIMING_AUDIT.md): registered Intel ports and RAM outputs, staged wide data selection, duplicated narrow address/control registers where needed, named CDC primitives with bounded delay/skew. No broad clock-group cuts, no seed sweep standing in for a structural fix. Later standalone and integrated fits must inspect warnings and all timing checks; no fit was run for this proposal.

### 5.5 Control and observability ABI

**UNVERIFIED additive ABI proposal:** advertise `VERSION=0x0001_0007` (product name 2.5 does not mean wire major 2). Preserve all v1.5 offsets, formats and MSI fields. Use currently unallocated `FEATURES[5]` only to announce the extension at BAR2 `0x0800`; extension feature bits live inside that block. Do not use `FEATURES[8]`. Audit the full implemented address decoder before allocating this window in RTL; an unimplemented read returning zero is not capability discovery.

| Offset | Proposed register / behavior (**UNVERIFIED requirement** for every row) |
| --- | --- |
| 0x800 / 0x804 / 0x808 / 0x80c | `EXT_ID`, `EXT_VERSION`, `EXT_LENGTH`, `EXT_CAPS`: bounded versioned discovery, including batching, prefetch, sequencer, lease hints and reason-counter availability. |
| 0x810 / 0x814 / 0x818 / 0x81c | `POLICY`, `BATCH_LINES`, `IDLE_LIMIT`, `PEER_AGE_LIMIT`. Reset defaults select a conservative profile; bounds checked, reserved bits rejected/counted. |
| 0x820 / 0x824 / 0x828 / 0x82c | `QOS_EPOCH`, `ENCODER_LINES`, `OTHER_LINES`, `QOS_STATUS`. Expose missed reservations and invalid configuration. |
| 0x830 / 0x834 / 0x838 / 0x83c | Snapshot request sequence, acknowledged sequence, status, counter index. One outstanding snapshot; busy/timeout explicit. |
| 0x840 / 0x844 / 0x848 / 0x84c | Stable counter low/high, domain ID and snapshot flags. Snapshot does not clear counters. Counter catalogue versioned by extension version. |
| 0x850–0x86c | Snapshot capture timestamps for AFI, HIP and control domains; cross-domain samples have bounded handshake skew, not claimed simultaneity. |
| 0x880–0x8bf | First-fault record: producer, context, epoch, job, failed sequence, last retired sequence, issued suffix bounds, stage, address and reason; explicit validity and record generation. |
| 0x900–0x9ff | Indexed sequencer grant table and status, with shadow configuration and validated commit while disabled/drained. Unused space reserved. |

**UNVERIFIED write/reset semantics:** policy/grant changes accepted only with affected producers disabled and proven drained; invalid writes leave state unchanged and increment a diagnostic. Counters are 64-bit saturating with an overflow flag, copied coherently into a per-domain snapshot bank. Reading low/high never races a live update. Capture timeout returns incomplete-domain flags, not stale data presented as current. Preserve legacy reset-generation width/meaning; add a wider diagnostic generation without pretending it proves transport quiescence.

**UNVERIFIED mode negotiation:** `POLICY[0]` enables batching, `[9:8]` enables descriptor prefetch for channels 1/0, and `[17:16]` enables their sequencer inputs; all reset to zero. Reset batch/idle/age settings are 4/8/256. Only an extension-aware owner may enable prefetch after accepting its suffix-fault contract; an old v1.5 client retains single-descriptor semantics. Selecting the fully buffered profile explicitly sets batch/idle to 64/2. Capability bits advertise implemented features; writing a mode whose capability is absent is rejected. This prevents an unchanged descriptor layout from concealing a changed fault contract.

**UNVERIFIED counter catalogue:** include all reasons in §4.3, packet/descriptor counts, accepted/completed/discarded operations, queue high-water marks, batch/switch histograms, peer age and QoS shortfalls. Normalize throughput to accepted payload bytes and measured time; packet emission, DDR acceptance and host completion are different counters.

### 5.6 Reset, faults and the second producer

**UNVERIFIED requirements preserving v1.5:** local reset stops new fetch/issue, freezes a precise accepted-work ledger, and drains or classifies every accepted transaction before acknowledgment. Preserve quarantine across local engine/channel resets. A lost completion does not make its tag safe to reuse; UR/CA and timeout paths follow the existing validated terminal/error rules. Do not clear a fault or reuse a host mapping because a timer expired. Keep existing DDR/TX watchdog behavior, including hard-fault/no-ack when drain cannot be proven.

**UNVERIFIED new-stage invariants:** reserve the entire packet's storage before pushing any beat; distinguish reserved, partially assembled, committed and emitted states. Reset may discard uncommitted local data only when its external obligations are accounted for. Already granted PCIe packets finish or produce a transport hard fault. Accepted DDR reads must consume their responses, including the C2H offered-read corner fixed in v1.5. Posted data must precede its CQ publication in the same ordered transport; use host DMA barriers before consuming payload.

**UNVERIFIED prefetch/fault contract:** reserve a completion slot before descriptor acceptance; maintain fetch, issue and retire cursors separately. After a fault, retire only proven earlier successes and publish a first-fault boundary plus the accepted suffix that is failed/uncertain. Younger writes may already have modified memory; never promise rollback. Every accepted descriptor receives exactly one terminal software classification, including abort, and never a false success. Hardware fault ledger capacity is reserved before accepting work.

**UNVERIFIED sequencer interface:** a ready/valid descriptor carries `{source[1:0], context[7:0], epoch[31:0], job[31:0], sequence[31:0]}` alongside direction, addresses, length and completion-sink identity. Host grants bounded host IOVA/card-page ranges and permissions; the sequencer cannot invent authority. Validate widened end-address arithmetic and page permissions before issue. Host SQ entries alone advance the host SQ cursor. Sequencer completions go to its reserved sink; sink backpressure stops acceptance, not someone else's CQ accounting. A channel fault/reset affects both producers on that channel and reports each producer's suffix separately.

**UNVERIFIED reset completion rule:** every accepted sequencer descriptor reserves a terminal record in a host-readable ledger, so a stopped consumer does not require dropping completion identity to reset. If that capacity or downstream transport cannot drain safely, retain a hard fault and withhold acknowledgment. Grant reuse requires a completed drain and a new epoch; 32-bit wrap is prohibited while identities can remain outstanding. Epoch mismatch rejects stale local work but cannot identify an old PCIe completion whose wire tag has been reused unsafely.

### 5.7 Host and driver impact

**UNVERIFIED requirements:** retain the v1.5 library compatibility check and add extension discovery; old clients get old descriptor/CQ layouts and safe default policies. Benchmark tools report common start/end and both-busy intervals, read the coherent counters, record placement, descriptor distribution, MPS/MRRS, completion-size histogram, thermal/error deltas and build provenance.

**UNVERIFIED production-driver work:** one owner per channel/grant context; Linux DMA API and IOMMU-backed mappings with direction-correct permissions, pinned lifetime, SG splitting at actual mapping/page boundaries, zeroed reserved fields and publication/consumption barriers. Preserve CQ validation and exactly-once ledger matching. A completion/timeout does not automatically authorize unmapping if drain is uncertain. Polling remains the correctness fallback; MSI is a notification hint. Crash, process exit and link-loss reclamation remain separate acceptance gates. The sequencer remains disabled until the grant and completion-sink path is qualified.

## 6. Performance model and predicted results

**INFERRED analytical model, not a new RTL simulation:** for average accepted batch length `N`, incremental switch cost `T` in AFI cycles, unhidden lease cost `L` per 4 KiB and row/bank penalty `R` per line:

```
Gddr = 12.8 * (1 - 133/1560) / (1 + T/N + R + L/64)  GB/s
Gduplex_each = max(0, (Gddr - 1.024 - 0.256) * 0.98 / 2)
```

**INFERRED assumptions:** the 133-cycle interruption is from retained controller simulation; base `T=4` follows §4; `T=8..12` is sensitivity for less favorable switching/row interactions, not measured same-bank calibration. `R=3/128` is an assumed three-cycle sequential bank-boundary cost per 8 KiB; `L=0` requires successful lease lookahead. The extra 2% is explicit scheduling/packet margin, not a fitted confidence interval. Average *achieved* N matters more than the configured maximum. Descriptor gaps and badly fragmented access can invalidate the optimistic assumptions.

**INFERRED model table, base T=4, with full encoder/other reservations:**

| Accepted lines / batch | DDR aggregate GB/s | DMA GB/s each |
| ---: | ---: | ---: |
| 4 | 5.787 | 2.208 |
| 8 | 7.686 | 3.139 |
| 16 | 9.195 | 3.878 |
| 32 | 10.195 | 4.369 |
| 64 | 10.782 | 4.656 |
| 128 | 11.102 | 4.813 |

**INFERRED predictions:** at N=64, T=4/8/12 gives **4.656/4.369/4.111 GB/s each** with the reservations. Same-bank performance belongs in this sensitivity analysis, not an unconditional 4.11 lower bound. With reservations idle and borrowed, the corresponding DMA-only range is about **4.74–5.28 GB/s each** after the same 2% margin. Random rows, serialized leases or short achieved batches can be worse. Exposed L=9 costs approximately another 0.6 GB/s each at the base N=64 point; counters decide whether lookahead actually removes it.

**INFERRED single-direction targets, inherited packet model:** at 4 KiB descriptors, H2C about 5.2 GB/s for 64-byte completions or 6.2 for 128-byte completions; C2H about 6.3. These require continuous packet supply, descriptor prefetch, a one-line-per-AFI engine, adequate credits and low host latency. At 128-byte MPS, a 128-byte posted payload occupies five 256-bit HIP beats including header/padding, giving `128/(5*4 ns)=6.4 GB/s` before descriptor/control overhead. PCIe Gen3 x8 raw payload encoding capacity alone is not the application ceiling.

**UNKNOWN:** achieved completion sizes, latency tail, post-fit FIFO layout, arbitration overhead under actual encoder traffic and final same-bank capacity. **UNVERIFIED acceptance target:** 4.0 GB/s each with ≥0.97 GB/s encoder traffic, across supported contiguous placements and 4 KiB descriptors, with no correctness regression. If measured shared service cannot support this, publish the measured lower envelope and keep the conservative 2.4/2.4 profile; do not silently remove encoder headroom or call the high profile accepted.

## 7. Acceptance plan

**UNVERIFIED future work only:** none of the following tests was run on hardware in this review. Later card activity requires its own authorization and build review; ordinary checks remain host-only.

| Stage | Required evidence / gate (**UNVERIFIED requirements**) |
| --- | --- |
| Existing baseline | Reproduce current software/RTL regressions before changes. Use paired Icarus/Verilator, the existing HIP BFM and real lease/fault-chain composition. Record exact source hashes and configuration. |
| Scheduler unit tests | Batch 1/4/8/16/32/64/128; empty/sparse/asymmetric sources; stalled selected command; credits at 0/1/full; long refresh/track stalls; reset at every transfer boundary. Assert stable payload, no loss/duplication, accepted-count batch accounting, reserved-credit conservation and bounded eligible-peer denial. |
| Composed controller tests | Generated controller with real engine and service; same/different banks, row boundaries, random page placement; unchanged baseline traffic plus the encoder trace. Separate controller-only assumptions from DRAM-model coverage. No Questa. |
| Protocol and lifetime | Completion splits 64/128 bytes, MPS/MRRS variants, host-latency 0.4–2.4 microseconds and tails, out-of-order/late/UR/CA/timeout, CQ full, stopped sink, all queue wraps, partial packets, page revocation, ECC SBE/DBE, reset generations and quarantine exhaustion. Real-DDR and behavioral-DDR benches must agree on externally observable outcomes. |
| Model gate | Within 5% of simulation across stated configurations; before a new-card prediction is trusted, within 10% of saved baseline groups without traffic-specific hidden retuning. Present same-bank residual explicitly if it fails. Calibrate host timing from observed latency counters, not throughput alone. |
| Offline implementation | Separate small fits as needed, then one integrated fit; timing/CDC audit, no unconstrained functional paths or waived new warnings, resource count and wide-memory mapping. Preserve platform constraints and other-client functionality. No Quartus run is part of this proposal. |
| First future card comparison | Instrumented baseline and four-line policy, then buffered increments. At least ten repetitions per direction/duplex, 4 KiB/64 KiB/1 MiB descriptors, 16 MiB comparisons matching the saved logs and longer steady-state windows. Capture common and both-busy rates, all reason counters and first faults. |
| Duplex/QoS qualification | Eight bank offsets, same-bank/different-row, SG pages, 1:1 and asymmetric load, actual or representative encoder traffic ≥0.97 GB/s plus other clients. High-profile gate ≥4.0 GB/s each, achieved batch distribution and QoS service-gap limit agreed with encoder before signoff. Unused reservations must be borrowable. |
| Integrity and recovery | Verify complete payloads with changing patterns/sequence tags, including host/card/page boundaries. Zero unexplained data errors, no new unaccounted PCIe/ECC faults, no premature mapping reuse or duplicate CQ. Repeat the 60-round reset pattern and add faults during each new stage and both producers. A later sustained ≥30-minute mixed-traffic run is a separate gate. |
| Coexistence | Encoder frame/deadline results, page retirement, management latency, telemetry validity, QSFP operation and fault isolation retain their own acceptance scope. No production claim from a DMA-only benchmark. |

**UNVERIFIED latency gate:** before the encoder coexistence run, its owner must supply or approve a maximum tolerated memory service gap. Until then report the full gap histogram and reservation shortfalls; average 0.97 GB/s alone cannot certify encoder real-time behavior. This missing latency constraint does not block instrumentation or the scheduler's offline correctness work.

## 8. Migration from v1.5

**UNVERIFIED proposed sequence; each increment separately reviewable and reversible:**

1. **Observe without changing scheduling.** Add versioned reason counters, coherent snapshots, accepted-switch and both-busy measurement; fix benchmark interval reporting. Reconcile counters against saved baseline arithmetic and simulation. Future card comparison establishes actual switch/row/refresh contributions.
2. **Change only arbitration.** Parameterized four-line/eight-cycle policy with batch-1 fallback, stable offered command and the existing payload/lease path. Verify all reset/fault tests and compare switch density, useful bytes and stalls. Keep this as a useful independent improvement if the bigger engine is deferred.
3. **Add ready-line storage and strict credits.** Introduce the 128-line H2C queue and independently accounted C2H response/TX buffering, with explicit reservation/commit/reset states. Test conservation/backpressure first; sweep batch lengths only after achieved occupancy supports them. Retain the old engine's supply-rate ceiling in predictions for this step.
4. **Widen and remove bubbles.** One 512-bit payload line per AFI cycle, registered RAM reads and packet assembly. Verify single-direction throughput and reset boundaries before enabling duplex performance settings.
5. **Prefetch descriptors and leases.** Separate fetch/issue/retire cursors, reserved CQ slots, current/next lease generations and suffix fault records. Qualify 4 KiB SG traffic; reject stale hints and page revocations. Measure removal of adapter stalls rather than assuming it.
6. **Compose the shared scheduler and QoS.** Join normal encoder/DMA clients at the common DDR point, retain service/fault barriers, add quotas, bank-aware hints and the reserved performance profiles. Use trace replay and coexistence tests before making the high profile the default.
7. **Enable second-producer/production-host features.** Grant table, identity, completion-sink reservation and crash recovery. Keep the sequencer feature off until these pass independently. Expand physical fault/FLR qualification only under a separately reviewed hardware plan.

**INFERRED sequencing rationale:** steps 1–3 test the suspected mechanism while preserving the established protocol engine. Steps 4–5 address independent single-direction and descriptor limits; step 6 makes the improvement valid for the whole card. No unverified controller-reordering or refresh change is hidden inside another increment.

## 9. Prior art, contribution and risks

| Source / evidence | Relevant lesson and boundary |
| --- | --- |
| **COMMUNITY-CONFIRMED, upstream source:** [LiteDRAM multiplexer](https://raw.githubusercontent.com/enjoy-digital/litedram/master/litedram/core/multiplexer.py) | Separate read/write states, bounded service periods, explicit direction delays and refresh handling are established practice. This is the closest scheduling reference. It does not prove our controller parameters or FPGA timing. |
| **COMMUNITY-CONFIRMED, upstream source:** [verilog-pcie](https://raw.githubusercontent.com/alexforencich/verilog-pcie/master/README.md) | Independent PCIe read/write engines and segmented dual-port RAM separate packet traffic from storage. Useful Corundum-family architectural precedent; not evidence of a shared-DDR scheduler or a measured Catapult duplex result. |
| **COMMUNITY-CONFIRMED, upstream source:** [LitePCIe DMA](https://raw.githubusercontent.com/enjoy-digital/litepcie/master/litepcie/frontend/dma.py) | Reader/writer streams, descriptor handling and buffering are separable. Pair with LiteDRAM's memory arbitration; independent DMA streams alone do not solve DQ turnaround. |
| **CONFIRMED, vendor documentation:** [AMD XDMA](https://docs.amd.com/r/en-US/pg195-pcie-dma/Configurable-Components-of-the-Subsystem) | Multiple independent direction engines share an AXI memory interface with arbitration. The transaction/burst boundary differs from alternating individual DDR lines. It is vendor IP, not open DMA RTL or a Stratix V replacement. |
| **CONFIRMED, vendor search excerpts:** [QDMA guide](https://www.amd.com/content/dam/xilinx/support/documents/ip_documentation/qdma/v3_0/pg302-qdma.pdf), [QDMA example use cases](https://xilinx.github.io/dma_ip_drivers/master/QDMA/DPDK/html/qdma_usecases.html) | Queue/descriptor and memory-mapped versus streaming separation help structure a driver. Open drivers are not open controller internals. No DDR batching policy or Catapult performance claim is established by these excerpts. |
| **CONFIRMED, vendor search excerpt:** [Intel mSGDMA](https://www.intel.com/programmable/technical-pdfs/683130.pdf) | Burst-enabled engines require adequate FIFO depth; the documented maximum burst/FIFO relationship illustrates storage-backed burst admission. mSGDMA is a descriptor/data-movement reference, not a drop-in Gen3 PCIe transport or proof of duplex DRAM efficiency. |
| **COMMUNITY-CONFIRMED, project search excerpts:** [Wupper manual](https://atlas-project-felix.web.cern.ch/atlas-project-felix/public/docs/firmware/wupper.pdf), [Wupper project](https://opencores.org/projects/virtex7_pcie_dma) | FIFO-oriented read/write DMA and 256/512-bit application paths are precedents for decoupling. These excerpts do not establish a DDR scheduler; full-duplex PCIe/FIFO operation must not be promoted to full-duplex DRAM performance. |

**INFERRED attribution:** direction batching/write draining, timeouts, queue decoupling, prefetch and bank awareness are prior art. The 512-bit engine, 64-line turns, lease hint and second producer already exist in the repository's parked proposals. This proposal's contribution is the generated-timing quantitative check against raw duplex logs, a conservative encoder budget, one shared direction policy with observable service bounds, correction of ABI/snapshot/credit ambiguities, and an incremental falsification/acceptance plan. It makes no novelty claim for a new DMA algorithm.

| Risk | Response / unresolved boundary |
| --- | --- |
| **UNKNOWN:** actual physical controller wait distribution | Instrument first; retain baseline/batch-1 control. Do not treat matching throughput as proof of a unique cause. |
| **INFERRED:** sparse or fragmented traffic prevents long batches | Work-conserving short-batch fallback; report achieved N. High-profile targets require explicit access-pattern qualification. |
| **INFERRED:** aggressive batching increases latency | Age bounds, reserved service and encoder trace/gap validation; rates alone are insufficient. |
| **INFERRED:** buffering increases outstanding fault exposure | Reservation/commit states, per-operation owner and fault suffix; no success before required completion/drain. |
| **UNKNOWN:** timing/resource cost of the complete design | Conservative M20K budget, staged selectors and later standalone/integrated timing audits. No predicted frequency is called achieved. |
| **UNKNOWN:** same-bank residual and host timing | Preserve the failing model comparison; use measured histograms and controller reasons to refine it. |
| **INFERRED:** changing EMIF reordering or tracking confounds diagnosis | Keep current generated policy for the primary design. Treat alternate IP settings as separate experiments with their own ordering/reliability gates. |
| **UNKNOWN:** production recovery and encoder service deadline | Keep v1.5 protections, keep sequencer disabled until qualified, and publish the unclosed acceptance gates. |

## Appendix A. Research URLs and network accounting

**CONFIRMED method:** bounded web searches, text-page/source opens and text finds only; no clones, installs or PDF/binary downloads to the workspace. Research bodies are preserved in research-ledger.json (not published: private build output, regenerable working data). Vendor PDF references above were read as search excerpts, not fetched as full PDF files. Existing local vendor/corpus files required no network transfer.

**CONFIRMED returned-text total:** **125,070 UTF-8 bytes (122.14 KiB)** across the four saved web-tool responses, including repeated excerpts and metadata. **UNKNOWN actual network download total:** the web tool does not report HTTP payload/wire-byte counts or its server-side retrieval traffic, so this is not a certified wire-byte total. No individual full document over 5 MB was requested. No basis exists to certify an exact total below 100 MB beyond the bounded text-only method; no large retrieval was attempted.

**CONFIRMED complete explicit URL-open/attempt list:** repeated open/find operations reuse the same URL. A direct local text-fetch attempt also failed at DNS resolution before returning content; no network-permission escalation was attempted.

| URL | Result |
| --- | --- |
| https://raw.githubusercontent.com/enjoy-digital/litedram/master/litedram/core/multiplexer.py | Text source read; later focused finds/opens. |
| https://raw.githubusercontent.com/alexforencich/verilog-pcie/master/README.md | Text read; focused find. |
| https://raw.githubusercontent.com/enjoy-digital/litepcie/master/litepcie/frontend/dma.py | Text source read; focused find/open. |
| https://docs.amd.com/r/en-US/pg195-pcie-dma/Configurable-Components-of-the-Subsystem | Text page read. |
| https://docs.altera.com/r/docs/683385/current/external-memory-interface-handbook-volume-2-design-guidelines/command-reordering | Inaccessible; relied on identified handbook search excerpts instead. |
| https://docs.amd.com/r/en-US/pg302-qdma/QDMA-Operations | HTTP 404; no claim based on unavailable page. |
| https://ohwr.org/projects/wupper/ | Inaccessible; project/manual search excerpts used instead. |
| https://gitlab.cern.ch/atlas-tdaq-felix/firmware/-/raw/master/README.md | Inaccessible; no source claim based on this page. |

**CONFIRMED search-result provenance:** the complete returned search URLs, including unused results, are preserved verbatim in the ledger. Sources actually used through excerpts are the Intel EMIF volumes, mSGDMA manual, AMD QDMA guide/use cases and Wupper manual/project linked above. Search-result appearance is not a claim that each linked page was opened or verified; unrelated and secondary results are not evidence for the technical conclusions.

## Appendix B. Validation performed for this proposal

**CONFIRMED:** `python3 build/goblindma-2.5/calculate.py` passed with `CALCULATIONS_PASS: 12 duplex, 12 stall-split, 36 sweep records; timing/budget/monotonicity checks`. It performed no hardware, network or simulator actions. The arithmetic is reproducible, not a behavioral scheduler proof.

**CONFIRMED skips:** no new Icarus/Verilator run, no Questa, no Quartus build, no `make check`, no card test. There is no production-code/build-flow change requiring the full regression; this proposal's implementation targets remain UNVERIFIED. Existing source/documents, factory artifacts, graph and encoder work were not edited by this task. Progress milestones and the initial tree status are under `build/goblindma-2.5/`.

## Review against the Stratix V findings (coordinator, 2026-11-18)

Read-only analysis of image `0CzORQ` (fit report, timing audit, register
locations from `quartus_sta` on the saved netlist) against
STRATIX_V_ROUTING_MODEL (not published: routing model derived from Quartus timing data, held pending legal review (Q5, clause 2.2.8)) and
QUARTUS_HIDDEN_SETTINGS (not published: Quartus testing results, held pending Intel licence clause 2.2.8 review).

| Check | Finding | Label | Consequence for 2.5 |
|---|---|---|---|
| Size | GoblinDMA 6,115 ALMs + DDR lease 510 = 3.8 % of the device | CONFIRMED (fit) | Batching and counters are small next to this |
| Clocks | `coreclkout_hip` (GCLK1) and `afi_clk` (GCLK12) are global, PLL or HIP made; no register-divided clock in the DMA path | CONFIRMED (fit) | Nothing to change |
| Placement | A compact vertical stack on the left: edge rows 34-64, engine 45-85, DDR lease 52-86, HPC II controller 77-105, PHY along the top edge; columns 1-50 | CONFIRMED (register locations) | Each hop is 10-20 rows, about 0.4-0.7 ns of routing by the model; distance is not the limit. Keep 2.5's batching logic in the lease/line-port area next to the controller |
| Worst setup, `afi_clk` 200 MHz | Engine tag-program table `t_prog[18][2] -> t_prog[5][3]`: 7 logic levels, 4.58 ns, slack +0.383 ns | CONFIRMED (audit) | The only near-limit GoblinDMA path. 2.5 must not add logic to it; prefetch's extra cursors belong in separate registered stages |
| M20K-sourced paths | 234 paths from RAM-block ports show -1.1 to -1.2 ns skew (RAM clock model); all logic-to-logic paths are within 0.3 ns; worst M20K-sourced slack +0.715 ns | CONFIRMED (audit) | Register every RAM output before decision logic, as now |
| Worst hold, `afi_clk` | +0.029 ns inside Intel's HPC II controller, not GoblinDMA (worst GoblinDMA hold +0.055) | CONFIRMED (audit) | None |
| `coreclkout` 250 MHz | Worst setup +0.593 ns, inside the HIP wrapper | CONFIRMED (audit) | Edge has margin |
| PCIe HIP edge | Routing next to the unconfigured HIP X0 costs at most about 0.13 ns | CONFIRMED (probe) | None |
| Settings | No Quartus setting beats seed variation | CONFIRMED (campaign) | Close timing by structure, not settings |
| Floorplan with the encoder | GoblinDMA, the memory service and the DDR controller occupy the left third and top-left; the encoder's DDR clients must reach the controller at the top left | INFERRED | Place the encoder's DDR scheduler next to the lease; budget one or two register stages for clients on the right half at 150 MHz |

### Addendum from the die map (2026-11-18)

Found by looking at the placement map (`scripts/die-map.py`, served at
`/die` on the status page) and then confirmed in the dump data.

| Check | Finding | Label | Consequence |
|---|---|---|---|
| Second-tightest `afi_clk` path | Memory service `bad_map|pending_page` -> its M20K: +0.385 ns, 34 columns long. It is the longest core path in the image. `t_prog` (+0.383) is short but deep; this one is shallow but long | CONFIRMED (dump) | The 2.5 timing gate covers both paths. Fix by distance (a register midway, or keeping the RAM close), not by pipelining logic |
| Memory-service RAM spread | Page map: 128 M20K over columns X47-87; page-owner tables: 128 over X5-57; rows 49-89 | CONFIRMED (dump) | RAM column count, not ALMs, drives the spread. The space east of X47 is not entirely free for the encoder. Consider smaller or closer tables when the encoder's DDR side is planned |
| Top-left density | 55 % of fabric registers lie in X0-60, Y60-107, 13 % of the die (DDR PHY, sequencer, controller, memory service, DDR lease, engine) | CONFIRMED (dump) | DDR pins are fixed on that edge, so every encoder DDR client routes into this corner. The likeliest congestion point; not yet measured |

The map shows registers and RAM, not combinational ALMs, so it understates
how full an area is.

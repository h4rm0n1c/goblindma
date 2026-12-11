# GoblinDMA v1.5 plan

Status (2026-11-18): Phases A and B done (`0CzORQ`); C-E not started. Now
part of the single [GoblinDMA plan (v1.5 + 2.5)](GOBLINDMA_PLAN.md), which
sets the order. Goal: the same architecture, made robust enough for a
consumer card and ready for a kernel driver and the AV1 encoder. Speed work
is GoblinDMA 2.5, after v1.5; v2 is superseded.

## Decisions (user, 2026-11-15)

| Decision | Choice |
| --- | --- |
| Name | **GoblinDMA** is the engine's internal name. Drivers and user-facing tools take the project name: **GoblinAV1** for ours |
| Encode command model | A card-side sequencer will also produce DMA work. The engine gets a second descriptor input (contract below) |
| No-IOMMU hosts | Refuse to run. Also refuse IOMMU passthrough (`iommu=pt`) and unsafe groups |
| Partial writes after an error with work in flight | Accepted only inside a defined queue-fault boundary (finding I6) |
| Descriptor prefetch | In v1.5, as a kernel-driver requirement (one descriptor per 4 KiB page) |
| Second test host | Open: recorded as a gap until the user says otherwise |

## Phase A: rename and independent review (done 2026-11-15)

- vdma → GoblinDMA across RTL, tests, host library, scripts and docs. BAR2 `ID`
  is now "GDMA". `make check` re-run after the rename.
- Adversarial review: [GOBLINDMA_REVIEW_2026-11-15](GOBLINDMA_REVIEW_2026-11-15.md).
  Verdict: **the host/card split is sound. The lifecycle around it is not
  ready.** Four critical findings (C1–C4), all re-checked against the source.

## Phase B: lifecycle and trust (first; one card build at the end)

| Item | Findings | Change |
| --- | --- | --- |
| B1 Acknowledged reset | C1, C2 | Channel reset becomes request → abort/drain from any state → acknowledgement, with a generation counter. The host resets its ring state only after the acknowledgement. Engine reset keeps the tag quarantine. Quarantine clears only after a transport-level reset that invalidates old completions |
| B2 Completion validation | C3 | libgoblindma keeps an outstanding-command ledger. Each completion must match the expected next head and a live command, carry a known status and zero reserved bits, and report bytes within bounds. Anything else faults the queue *without* releasing buffers |
| B3 Mapping lifetime | C4 | Unmap failure is propagated. The buffer is kept and marked uncertain, never freed while still mapped. Mappings get direction-specific access: SQ read-only to the device, CQ write-only |
| B4 Range and queue checks | I1, I2 | Full start+length end checks in RTL (33-bit card, 65-bit host) and in the library. Ring configuration is validated and latched at enable. Doorbells are checked against occupancy, and a bad doorbell sets a sticky administrative fault instead of being trusted |
| B5 Progress watchdogs | I5, M2 | Bounded progress for DDR responses, TX, admission and BME pause. A sticky first-fault record (queue, stage, address, generation), readable even when the CQ is broken |
| B6 Interrupts | I4 | Vectors validated against the allocated count. A defined arm/drain/recheck contract and a library wait helper. Pending MSI must not block idle |
| B7 Capabilities | M1 | VERSION and feature bits for reset/ack semantics, limits, prefetch and sequencer input. The library refuses hardware it doesn't understand |
| B8 Tests | M3 | The review probes become regression tests that expect the fixed behaviour. New tests: a late completion after reset and tag reuse; a reset in the middle of a packet; reset in every channel state; corrupted completion entries |

Also in this build: the DDR line-port stall counters (to explain the
38-cycle-per-page stall), and removal of the DDR interface's two JTAG debug
masters once confirmed unused.

**Status 2026-11-15 (source; simulation passed, card not yet built):**

- B1, B4 (RTL), B5, B6 (RTL), B7: implemented in `hardware/goblindma/rtl`. The
  contract is in [GOBLINDMA_CTRL](GOBLINDMA_CTRL.md#v15-register-and-reset-contract-2026-11-15).
- Found by the new bench and fixed:
  - a soft CQ_HEAD fault at every reset request (doorbells zeroed a cycle
    before the abort registered);
  - a C2H drain that could strand a posted offer;
  - reset acknowledgement before the channel's writes left the edge;
  - register completions passing posted writes (PCIe ordering);
  - a root-port model that reused outstanding tags.
- B2, B3, B4 (library), B6 (library), B8 (host): libgoblindma, by Codex terra
  under `build/goblindma-v15-host/BRIEF*.md`, reviewed by the coordinator.
- The JTAG debug masters are **not** unused: `scripts/read-ddr-ecc-csr.py`
  reads the controller's ECC counters through `if_csr_m0`
  ([VALIDATION](../VALIDATION.md)). They stay until those counters are exposed
  in fabric. They cost about 672 ALMs.
  - **Decided 2026-11-15:** the sequencer debug master `dmaster` is already
    removed. `if_csr_m0` fails hold on TCK in `i8Nxyr` (design rule 6).
  - The next product build exports the controller CSR port
    (`CTL_CSR_CONNECTION=EXPORT`, an Avalon-MM slave on `afi_clk`) and
    reads the ECC registers 0x130–0x134 through the PCIe control plane.
    That removes `if_csr_m0`.
  - This change is folded into that build together with the `i8Nxyr`
    changes; there is no separate build. The standalone DDR bring-up images
    keep JTAG access.

## Phase C: features, with identity (second card build)

- **Descriptor prefetch.** Separate fetch, issue and retire cursors. Completion
  space is reserved before fetching. On a fault, a queue-fault record names the
  last retired and failed sequence and the invalidated suffix, and the host
  fails that suffix exactly once (I6).
- **Second descriptor input**, per the review's contract:
  - **Authority.** The host grants the job: buffers, card leases and context. The sequencer only derives DMA inside that grant.
  - **Identity.** Each descriptor carries `{source, context, epoch, job, sequence}` from acceptance to retirement.
  - **Retirement.** Host SQ entries alone advance the SQ head. Sequencer work completes to a sequencer completion sink.
  - **Resources.** Credits are reserved before a descriptor is accepted.
  - **Arbitration.** Fair, and only at packet boundaries.
  - **Reset.** A reset covers both producers.
- **Encode job protocol (design only).** A short spec for host jobs → sequencer
  → DMA, shaped by the V4L2 stateful encoder (independent OUTPUT/CAPTURE
  progress, valid-byte counts, drain, stream reset). It defines what the
  second input carries.

## Phase D: host lifecycle

- Reattach after a crash with a new session epoch: the engine is proven idle
  before DMA is enabled.
- Card pages are allocated and freed per session, with cleanup after drain
  (fixes the page leak).
- Function reset: find out whether our HIP advertises FLR. Implement it or
  document the fallback (a secondary bus reset needs user approval).
- One open user at a time until the kernel driver (I8).

## Phase E: card validation (each load needs the user's go-ahead)

1. Load, link and inspect checks; the descriptor-size sweep; stall counters
   compared with the model.
2. Soak for hours: both directions at once, random sizes, byte-checked.
3. Recovery under load: kill the process and reattach, channel and engine
   resets in every state, a hot reset (with approval).
4. Fault injection:
   - an unmapped host buffer, both directions;
   - a card page the DMA doesn't own;
   - BME off mid-transfer;
   - a corrupted ring configuration;
   - MSI masked.
5. The second host, if available. Cold boot from flash only on explicit
   instruction.

## Exit criteria

- Every Phase E item passes on the card, with evidence on the RAID.
- Every review finding is either fixed, with a test, or documented as a known
  limit with the reason.
- No unexplained results (the page stall is understood or documented).
- 4 KiB-descriptor throughput meets a target set from the model before the
  Phase C build.
- Large-descriptor throughput no worse than 1HNa59 ((card figure omitted)).

## Not in v1.5

- the v2 datapath (512-bit, the no-idle packet former, a two-bank reorder buffer);
- a DDR controller replacement;
- turning off the adaptive equalization block;
- the kernel and V4L2 driver itself (v1.5 makes it possible);
- multi-user isolation;
- MSI-X.

# GoblinDMA adversarial host/card review

> **Provenance.** Independent adversarial review by Codex (`gpt-6-astra`, effort high),
> 2026-11-15, of a snapshot taken just before the vdma → GoblinDMA rename. Paths
> below use the snapshot's old names (`vdma/rtl/vdma_channel.sv` is now
> `hardware/goblindma/rtl/goblindma_channel.sv`, `libvdma/vdma.c` is now
> `host/linux/libgoblindma/goblindma.c`, `VIDEO_DMA_*.md` is now `GOBLINDMA_*.md`);
> line numbers matched the renamed files at the time. The coordinator re-checked
> C1–C4 and I1 against the live source. The probes are kept in
> `tests/goblindma/review_probes/` (not part of `make check`: they reproduce the
> defects until the fixes land, then become regression tests).

Reviewed 2026-11-15. **The partition is defensible; the current recovery and
buffer-lifetime contract is not ready for a consumer driver.** Four critical
findings precede the performance work. Descriptor prefetch and a card sequencer
increase their consequences.

## Scope and evidence

All `file:line` references below are relative to
`build/goblindma-review/snapshot/`, not the changing live implementation.
`CONFIRMED` means seen in that snapshot; reproduced behavior is explicitly
identified as an offline unit/model result. `INFERRED` identifies consequences
or proposed design rules. `UNVERIFIED` identifies missing integration/physical
proof. External normative claims are marked CONFIRMED **in the linked primary
source**, not on this card. Recommendations are prescriptions, not implemented
capabilities. Snapshot SHA-256 values are in `snapshot-sha256.json`.

The brief's throughput measurements are accepted as supplied context, not
remeasured or associated with a new source revision. The snapshot implements
one descriptor at a time per channel (`vdma/rtl/vdma_channel.sv:8–17`);
prefetch is a proposal (`VIDEO_DMA_V2_DESIGN.md:3–8,211–242`). It has no second
sequencer input (`vdma/rtl/vdma_engine.sv:37–105`). The earlier review is
historical: several of its findings were fixed, and its assumptions are not
independent PCIe proof. No hardware or device files were accessed.

## Critical findings

### C1 — Engine reset destroys the quarantine boundary while old traffic survives

**CONFIRMED:** `libvdma/vdma.c:609–627` resets both channels/tag pool with two
20-us sleeps and checks errors/quarantine, without disabling BME, draining or
establishing a transport reset. `vdma/rtl/vdma_core.sv:182–183,244–246` gives
the edge the platform reset and the engine its separate reset.
`vdma/rtl/vdma_edge.sv:180–227` leaves read, posted-data/header, event and kill
FIFOs alive; its tag table uses `rst250_n` (`:162–167`). Engine reset clears
allocation/quarantine (`vdma/rtl/vdma_engine.sv:273–280`). Startup repeats the
engine-only reset without first proving the previous session quiescent
(`libvdma/vdma.c:465–490`). The source itself states a stronger precondition
than the library enforces (`vdma/rtl/vdma_core.sv:6–9`).

**INFERRED failure:** delay completion for tag 0, time it out, reset, reissue
tag 0 for a same-sized read, then deliver the old completion. Its tag, byte
count and progress can match the new request. Alternatively reset during a
posted packet: surviving rows/headers/events belong to the old session while
the new engine has forgotten their ownership. Corruption is possible; a
software epoch alone cannot distinguish old PCIe completions with the same
requester ID/tag. **UNVERIFIED:** exact HIP handling of these late packets.
The existing test releases delayed packets and waits before reuse
(`vdma/vdma_engine_tb.sv:565–574,632–639`), so it does not close this gap.

**Recommendation:** separate queue reset from transport recovery. Preserve
quarantined tags across queue/engine-local reset. Clear them only after a
qualified function/link reset and reinitialization that invalidates old
transactions. Require an acknowledged stop covering both channels, posted
traffic, CDC queues, tag kills/events, MSI and DDR drain. For an unresponsive
transport, isolate it and fail outstanding jobs; do not claim an arbitrary
longer sleep proves cancellation. Add late-after-reset/reuse and mid-packet
reset tests.

### C2 — Channel reset can report success while the old descriptor still runs

**CONFIRMED:** `libvdma/vdma.c:588–606` accepts reset on any configured channel,
zeros host CQ/accounting after a fixed sleep, then treats ERROR=0 as success.
RTL honors `reset_req` only in IDLE or STOP
(`vdma/rtl/vdma_channel.sv:262–274,358–361`), not FETCH/DATA/CQ. The register
write immediately zeros doorbells (`vdma/rtl/vdma_ctrl.sv:289–295`).
**Offline reproduction:** the channel probe holds reset for 100 cycles in
FETCH; it remains there with a request pending.

**INFERRED failure:** reset during a long or stalled descriptor; the host
forgets outstanding buffers and reuses ring entries while the old transfer
later writes data/CQ. ERROR can still be zero throughout. After reset,
`drained()` sees zeroed software pointers and can permit freeing buffers
(`libvdma/vdma.c:296–324,397–402`).

**Recommendation:** immediately reject reset outside a documented stopped,
drained state, or implement a request/acknowledgement reset FSM with abort and
drain. Publish a generation and reset-complete status; reinitialize rings only
after acknowledgement and no further old CQ writes. A zero error code is not
an acknowledgement. Make setup/start/reset/stop legal-state transitions explicit.

### C3 — A forged or corrupted CQ entry can retire work the card never finished

**CONFIRMED:** `libvdma/vdma.c:551–583` checks only phase, accepts any byte
count/cookie/status/head and masks `sq_head` into range. It neither verifies
an outstanding command nor associates a completion with an immutable submitted
descriptor. `:296–324` uses those heads for buffer-release permission;
`libvdma/vdma-tool.c:90–105` trusts the bytes to finish a transfer.
**Offline reproduction:** with two outstanding descriptors, a fake success
CQE with bytes `0xffffffff`, cookie 999, nonzero reserved data and head 2 is
accepted; `drained()` becomes true and all seven SQ slots appear free.

**INFERRED failure:** buggy device data, stale writes after reset, or malicious
CQ contents cause premature buffer reuse, wrong frame association or false
success. Merely constraining `sq_head < size` would not repair this.

**Recommendation:** maintain an outstanding ledger keyed by queue, session,
submission sequence and cookie. In this in-order protocol require the expected
next head, a live expected command, known status, valid flags/reserved bits,
and bounded bytes (success equals requested length for current raw DMA).
Descriptor-fetch errors legitimately use cookie 0: correlate them through the
expected slot/sequence, not an arbitrary cookie lookup. Reject duplicates and
unsolicited entries; fault the queue without releasing its buffers. Maintain
buffer references independently of SQ capacity. A malicious device can still
lie consistently; IOMMU isolation limits its reach, not its honesty.

### C4 — Unmap failure is ignored before host memory is freed

**CONFIRMED:** `libvdma/vdma.c:304–310` discards `dma_unmap`'s result, unlocks
and frees memory, then deletes its record. The VFIO backend explicitly detects
failed or short unmaps (`:749–753`). **Offline reproduction:** an injected
failed unmap leaves the model mapping present, but `vdma_buf_free` returns 0
and clears the caller's buffer.

**INFERRED failure:** a mapping can still address storage returned to the
allocator. This also applies to the permitted successful-completion/free path
while BME remains enabled; future DMA or a reset bug can access reused memory.
A conservative leak is preferable to an undocumented stale mapping.

**Recommendation:** propagate full-unmap failure, retain the allocation and
mapping record, mark the handle uncertain, and require successful revocation
or established isolation before freeing. Give SQ mappings device-read access
and CQ mappings device-write access; map payloads by direction where possible.
All mappings are currently read/write (`libvdma/vdma.c:736–746`). Test partial
unmap, ioctl failure, and cleanup retry without double free.

## Important findings

### I1 — End-address arithmetic is inconsistent and permits DDR wrap

**CONFIRMED:** RTL checks the card address's upper bits but not card+length
(`vdma/rtl/vdma_channel.sv:128–138`); line address additions truncate to 26
bits (`:414–416,428–430`). **Offline reproduction:** `card=0xfffff000`,
`length=8192` passes `d_ok`. Its second page wraps to DDR page zero.
The page guard still prevents foreign/unallocated pages; it does not prevent
corruption of another page already owned by the same DMA client
(`vdma/rtl/vdma_ddr_lease.sv:9–24,126–130`).

The library's unsigned `iova+len` and `card_addr+len` checks also wrap
(`libvdma/vdma.c:329–334,520–522`). Both accept
`0xfffffffffffff000 + 8192` in the offline probe. RTL rejects these high/wrapped
inputs, so that library defect alone is not a demonstrated DDR escape.

**Recommendation:** validate the entire range before side effects in both
layers: `start <= limit` and `len <= limit-start`; use 65-bit host and 33-bit
card end checks in RTL. Validate mapping end and allocation-rounding arithmetic
(`libvdma/vdma.c:257–271`) too. Reject ring-base+ring-size wrap/alignment errors.
Add end-of-4-GiB, end-of-64-bit and exact-boundary tests in both directions.

### I2 — Queue configuration and doorbells are trusted beyond their contract

**CONFIRMED:** control accepts raw ring bases, size zero and unchecked CQ heads
(`vdma/rtl/vdma_ctrl.sv:255,299–310`). Only SQ tail range is checked;
CQ space is an equality against the unmasked head
(`vdma/rtl/vdma_channel.sv:123–126`). **Offline reproduction:** CQ_HEAD=65535
for an eight-entry ring still advertises space. Any masked next-tail can never
equal that value. An in-range but dishonest head can similarly release entries
that were never consumed. Configuration writes require disabled, not idle.

**INFERRED failure:** CQ overwrite, misaligned ring TLPs, or a CQ base changing
after disable while the current descriptor is still completing. Over-advancing
SQ tail can expose unwritten descriptors. A malicious privileged VFIO owner
already controls its DMA domain, but a buggy driver should get a bounded queue
fault, not unpredictable writes or hangs.

**Recommendation:** atomically validate/latch configuration at enable, only
after disabled-and-drained acknowledgement. Check bases, spans, sizes 1..15,
vector allocation, and legal modular producer/consumer advances against known
occupancy. Fault invalid doorbells with a separate sticky administrative cause;
do not depend on the damaged CQ to report its own failure. Kernel clients must
never receive raw ring/BAR authority.

### I3 — Crash/reload isolation is delegated to an unqualified external mechanism

**CONFIRMED:** uncertain cleanup intentionally keeps mappings open
(`libvdma/vdma.c:638–689`); the tool asks the process to remain alive and cannot
block SIGKILL (`libvdma/vdma-tool.c:31–43`). The live backend requires a viable,
isolated group and TYPE1 IOMMU (`libvdma/vdma.c:807–858`), but does not establish
FLR support or invoke a qualified function reset. `vdma_top` exposes domain
resets, not a function-reset protocol (`vdma/rtl/vdma_top.sv:1–104`). Platform
documentation attributes resets to HIP reset status and nPOR
(`VIDEO_DMA_PLATFORM.md:60–78`); that is not an FLR implementation trace.

**INFERRED failure:** process crash/OOM kill bypasses library stop. A subsequent
session cannot trust previous ring pointers, in-flight traffic, DDR contents or
leases. **UNVERIFIED:** the deployed kernel/VFIO/IOMMU's close/reset behavior
and this generated HIP's FLR advertisement. It would be incorrect to claim a
process crash necessarily corrupts unrelated host memory: VFIO/IOMMU may
contain it. It is equally incorrect to call process-lifetime pinning a proof.

**Recommendation:** qualify kernel-owned teardown on exit, unbind and remove;
quiesce or isolate before unmapping. Implement/verify FLR if supported, or an
explicit function reset and safe bus-reset fallback with scope documented.
New sessions require a fresh acknowledged epoch before enabling DMA. Preserve
page retirement while reclaiming/sanitizing session allocations. Keep the
no-IOMMU refusal; also distinguish translated protection from passthrough or
unsafe group/interrupt-remapping configurations. [VFIO primary documentation](https://docs.kernel.org/driver-api/vfio.html)
confirms the IOMMU/group isolation model, not this card's teardown qualification.

### I4 — MSI delivery has no host rearm contract, and vector validation disagrees

**CONFIRMED:** the edge sets a pending bit after a marked packet and clears it
when requesting MSI, not when the host consumes CQ entries
(`vdma/rtl/vdma_edge_tx.sv:235–247`). CQ_HEAD updates do not reassert a
notification (`vdma/rtl/vdma_ctrl.sv:299–300`). The library accepts vectors
0..31 (`libvdma/vdma.c:405–408`), the edge defaults to four
(`vdma/rtl/vdma_edge_tx.sv:39,137,244–245`), and `vdma_irq_enable` registers
only two eventfds (`libvdma/vdma.c:631–635`). Vectors >=4 produce no pending
bit in that default edge; 2/3 are not supplied by the current eventfd API.

**INFERRED failure:** lost/coalesced notification or budgeted CQ draining
followed by sleep can leave work stranded; invalid vectors silently suppress
wakeups. IRQ-enabled CQ writes while PCI MSI is disabled can also leave pending
bits holding `edge_idle` false, so orderly stop fails. Polling users avoid the
wake-up dependency; the library provides no wait helper
(`VIDEO_DMA_HOST.md:126–127`). **UNVERIFIED:** internal HIP MSI arbitration.

**Recommendation:** validate vectors against the actually allocated count;
support shared-vector fallback. Define arm, drain, arm/recheck and pending-CQ
notification semantics; never sleep merely because one poll found nothing.
Add count/time moderation with a bounded final notification, error bypass,
mask/unmask handling and a watchdog. MSI is not inherently reorderable past
already ordered data writes: [Linux MSI documentation](https://docs.kernel.org/PCI/msi-howto.html)
confirms that guarantee. The earlier review's concern is specifically the
HIP's separate ingress/arbitration path, not permission to violate PCIe order.

### I5 — Read-tag timeouts are not an end-to-end progress or cancellation bound

**CONFIRMED:** read ages start at pool grant and advance only with BME
(`vdma/rtl/vdma_engine.sv:202–213,225–229,282–285,314–320`). DDR waits and
posted-stream backpressure have no corresponding timeout
(`vdma/rtl/vdma_channel.sv:211–214,319–356`;
`vdma/rtl/vdma_ddr_lease.sv:120,162–170,236–240`). ERROR is latched only after
CQ handoff (`vdma/rtl/vdma_channel.sv:345–352`). Overflow/underrun bits are
observational, not an engine fatal gate (`vdma/rtl/vdma_edge.sv:271–305`).

**INFERRED failure:** BME off freezes timeout age; no MSI/CQ can leave. A lost
DDR response, AFI reset during active work, or permanent TX stall can hang past
50 ms without the promised error notification. An unmapped H2C read can error
or time out; an unmapped C2H posted write has no PCIe completion to translate
into descriptor status. The CQ itself may be unmapped and disappear, or remain
mapped and report success despite a rejected payload write.

**Recommendation:** separate execution/transport fault state from CQ delivery,
record first fault before attempting notification, and expose a sticky fatal
status with command/source/address/epoch. Add bounded progress watchdogs for
admission, DDR, TX, BME suspension and recovery. Route IOMMU/AER faults to
session failure in the kernel. A deadline authorizes recovery, not freeing or
resubmitting buffers. Make timeout configuration/capabilities honest about the
fixed timer and advertised PCIe completion-timeout behavior.

### I6 — “Younger descriptors have no CQ; resubmit” needs a transaction boundary

**CONFIRMED:** the v2 proposal permits younger H2C writes after a late DDR
error, suppresses younger CQEs and leaves their consumption pointer unadvanced
(`VIDEO_DMA_V2_DESIGN.md:211–242,425–429`). Current RTL has only one active
descriptor per channel, so this is a design-contract issue, not a reproduced
prefetch bug. Current error CQEs report zero bytes despite possible partial
writes (`vdma/rtl/vdma_channel.sv:341–344`).

**INFERRED failure:** a younger descriptor can overlap an older destination;
“their own pages” is not enforced by DMA-client-wide ownership. A second
channel or encoder may consume partial data. Once an encode command/reference
update/output publication has happened, blind replay is not idempotent.
The host also needs to distinguish completed, failed, aborted and outcome-
unknown commands even if individual younger CQEs are intentionally omitted.

**Recommendation:** allow speculative writes only into exclusive unpublished
buffers. Maintain separate fetch/issue/retire cursors and reserve CQ capacity
before prefetch, as proposed. Define a queue-fault record containing epoch,
last retired sequence, failed sequence and the submitted suffix invalidated;
acknowledge drain before retry/reuse. Host completes that suffix to userspace
as failed/aborted exactly once. Retry raw copies only with source buffers still
pinned and unchanged; restart codec state or use a documented command commit
point. Do not label bytes=0 as proof no side effects occurred. This semantic
change deserves a negotiated feature/version, not just a performance bit.

### I7 — Page descriptors do not by themselves solve kernel scatter or codec output

**CONFIRMED:** both endpoints must start on 4-KiB boundaries and lengths are
256-byte multiples (`VIDEO_DMA_SPEC.md:59–70`; `libvdma/vdma.c:520–522`).
The descriptor carries one contiguous card range. The host tool rejects
noncontiguous card allocations (`libvdma/vdma-tool.c:329–339`), and no card
free API exists (`libvdma/vdma.h:151–154`). CQ success reports the rounded
transfer length, not an encoder-supplied byte count
(`vdma/rtl/vdma_channel.sv:341–344`), despite the header's “valid bitstream
bytes” wording (`libvdma/vdma.h:101–105`).

**INFERRED failure:** imported buffers/planes may have offsets or scatter
segments unsuitable for this alignment; a mapped SG list is not guaranteed
to be one contiguous IOVA. Prefetch hides descriptor latency, not those
representation limits. At (card figure omitted), 4-KiB segments require about 1.46 million
descriptors and CQEs per second per direction (INFERRED arithmetic): batch
doorbells/interrupts and measure host CPU cost, not just FPGA bandwidth. Rounded C2H output can disclose stale DDR tail bytes
or overrun an undersized destination if encoder length/capacity is unchecked.
Repeated session opens also leak card pages without reclamation.

**Recommendation:** keep hardware scatter lists optional pending measured
need, but define a supported kernel buffer allocation/import policy now:
DMA-API mapped segments, explicit alignment rejection or bounce buffers, and
paired host/card segment splitting. Separate frame/plane/group identity and
valid output length from padded DMA length/capacity; zero padding that becomes
host-visible. Add session-owned DDR allocation/free after drain. The
[Linux DMA API guide](https://docs.kernel.org/core-api/dma-api-howto.html)
defines mapped SG segments and DMA synchronization; an enabled IOMMU is not a
promise that every buffer arrives as one segment.

### I8 — Two transport channels are not isolation between encoder sessions

**CONFIRMED:** channel identity is only direction; leases grant access to a
single DMA client (`vdma/rtl/vdma_ddr_lease.sv:9–24`), and the library is not
thread-safe (`libvdma/vdma.h:25–26`). Both channels share tags, admission,
posted transport and DDR arbitration (`vdma/rtl/vdma_engine.sv:166–213,345–406`).
A tag-pool recovery resets both. Registers expose no session/context or owner
in descriptors/CQEs (`VIDEO_DMA_SPEC.md:102–122`).

**INFERRED failure:** multiple users sharing raw access can overwrite each
other's owned pages/rings; H2C and C2H to the same page race without a job
fence. One session's quarantines reduce the other's available resources.

**Recommendation:** a kernel driver exclusively owns BARs, rings and IOVAs;
multiplex software contexts over the two directions, or initially enforce one
open encoder context. Add per-session buffer/lease handles, quotas, fair
scheduling and dependency fences. Define whether fatal transport recovery
fails every context. More hardware queues, MSI-X or SR-IOV are not prerequisites
for correctness; explicit isolation and a documented scheduling policy are.

## Minor findings

### M1 — Capability discovery is too thin for the planned ABI changes

**CONFIRMED:** attach checks magic, major 1 and two channels
(`libvdma/vdma.c:225–251`); CAPS contains tags/MPS/MRRS/BME only
(`vdma/rtl/vdma_ctrl.sv:174–180`). Recovery hardcodes 32 tags
(`libvdma/vdma.c:623–624`). v2 proposes version 1.1 and a performance flag
(`VIDEO_DMA_V2_DESIGN.md:245–250`).
**INFERRED failure:** an old driver silently applies old reset/error semantics
to new hardware. **Recommendation:** advertise descriptor/CQE sizes, address
widths, alignment, limits, reset scope/ack, sequencer/prefetch behavior and
interrupt count; reject incompatible required features before publishing IOVAs.

### M2 — Public helper bounds and diagnostic context need hardening

**CONFIRMED:** `vdma_sq_space`, `vdma_kick`, `vdma_channel_stopped` index `ch`
without range validation (`libvdma/vdma.c:496–501,544–548,586`); status stores
only code/cookie (`vdma/rtl/vdma_ctrl.sv:202`).
**INFERRED failure:** API misuse can access outside the channel array; a cookie
0 fetch failure cannot identify a bad IOVA through current diagnostics.
**Recommendation:** validate all public arguments; keep a first-fault record
with queue/source/sequence, address, stage and hardware generation. These are
host-library robustness defects, not evidence that a card controls `ch`.

### M3 — Stale documentation and idealized tests can conceal recovery regressions

**CONFIRMED:** SPEC still begins “no RTL” (`VIDEO_DMA_SPEC.md:3`), while later
documents record card execution. The host model resets synchronously
(`libvdma/vdma_model.c:281–287`) and writes phase last (`:144–148`); real RTL
sends a single CQ TLP (`vdma/rtl/vdma_edge_tx.sv:23,175–180`). Existing hardware
measurements do not validate these model assumptions.
**INFERRED failure:** readers treat historical status or model success as
consumer recovery signoff. **Recommendation:** maintain one current ABI and
reset state machine, label old reviews, and add asynchronous fault tests that
do not grant reset/drain merely because the driver asked for it.

## Responsibility split: concrete comparisons

**CONFIRMED in sources; suitability judgments INFERRED.** These are architectural
comparisons, not claims that GoblinDMA implements any of these standards.

| Reference | Concrete comparison and consequence |
| --- | --- |
| NVMe | Host-managed SQ/CQ memory, doorbells, command IDs and phase detection are a good borrowing. NVMe SQHD means entries consumed, not commands completed; GoblinDMA deliberately keeps it at retirement, which is simpler but must not change accidentally with prefetch. NVMe has invalid-doorbell handling and reset readiness; the missing acknowledged lifecycle here hurts much more than having only two queues. No need to copy its storage command set. CONFIRMED: [NVMe 1.4c §§4.1,4.6,7.3.2](https://nvmexpress.org/wp-content/uploads/NVM-Express-1_4c-2021.03.09-Ratified-3.pdf); snapshot `VIDEO_DMA_V2_DESIGN.md:227–229`, `vdma/rtl/vdma_channel.sv:334–349`. |
| AMD/Xilinx QDMA | Device logic supplying descriptors has precedent: bypass carries address/length, QID/function, completion index and error/marker information, and supports credit-controlled fetching. Thus the second input is reasonable; a bare address/length mux without identity and retirement is the dangerous deviation. QDMA's explicit error-descriptor handling also illustrates why user logic cannot simply lose a failed batch. CONFIRMED: [PG302 bypass ports](https://docs.amd.com/r/en-US/pg302-qdma/QDMA-Descriptor-Bypass-Input-Ports), [descriptor errors](https://docs.amd.com/r/en-US/pg302-qdma/Handling-Descriptors-With-Errors), [bypass flow](https://docs.amd.com/r/en-US/pg302-qdma/Internal-and-Bypass-Modes); snapshot `vdma/rtl/vdma_engine.sv:37–105`. |
| virtio | Available/used ownership, descriptor chains, negotiated features and acknowledged device/queue reset are useful precedents. Split-ring 16-bit indices are monotonic modulo 65536, unlike GoblinDMA's indices modulo queue size; do not transplant its arithmetic. GoblinDMA's bounded flat descriptors are acceptable for controlled allocation, but reduce import flexibility. Its missing reset acknowledgement and feature negotiation hurt. CONFIRMED: [virtio 1.2 §§2.4,2.6.1,2.7,4.1.4.3](https://docs.oasis-open.org/virtio/virtio/v1.2/virtio-v1.2.html); snapshot `libvdma/vdma.c:538,576–578,588–606`. |
| V4L2 stateful encoder | OUTPUT raw frames and CAPTURE bitstream buffers are independent queues; reordering and delayed output are permitted, so transport completion is not an encode completion. The host owns queued buffer lifetime/controls; the card may own codec scheduling/reference state. H2C/C2H can implement the transport underneath, but need a job protocol for timestamps, valid bytes, drain and stream reset. CONFIRMED: [Linux stateful encoder §§4.5.2.6–9](https://docs.kernel.org/userspace-api/media/v4l/dev-encoder.html); snapshot `VIDEO_DMA_SPEC.md:30–33,113–122`. |

**INFERRED recommended split:** host/kernel owns authorization, mappings,
queue/session lifetime, buffer capacity, user controls and recovery. The card
owns packetization, bounded transfer scheduling, lease enforcement and codec
execution. A sequencer may derive transfers only from host-authorized jobs.
Retain no-IOMMU refusal for this product; NVMe and other kernel drivers' ability
to run without an IOMMU does not oblige this device to support that threat model.
It is a consumer compatibility restriction that must be reported clearly.

## Requested failure-scenario audit

Labels apply to the cited mechanism; consequences/safety judgments are INFERRED
unless explicitly UNVERIFIED. “Contained” does not mean data valid or retry safe.

| Scenario | Today, evidence, and safety judgment |
| --- | --- |
| Host process crash / SIGKILL | CONFIRMED: no guaranteed library cleanup; fail-stop cannot block SIGKILL (`libvdma/vdma-tool.c:31–43`). VFIO/IOMMU cleanup is external. UNVERIFIED end-to-end containment/reopen; require C1/C3/I3 before promising recovery. |
| Driver reload / reopen | CONFIRMED: startup engine reset, no session generation (`libvdma/vdma.c:465–490`). INFERRED stale traffic and persistent DMA-owned DDR can cross sessions; unsafe without qualified teardown/reset. |
| Hot reset / PERST / FLR | CONFIRMED: documented HIP/nPOR reset routing and DDR flush (`VIDEO_DMA_PLATFORM.md:60–99`, `vdma/rtl/vdma_top.sv:274–276`). UNVERIFIED actual hot-reset/FLR coverage and HIP advertisement; engine-local reset is not FLR. Require all-domain reset and host invalidation of pending jobs. |
| BME toggling | CONFIRMED: gates new reads/TX grants and MSI, timer freezes; buffered work survives (`vdma/rtl/vdma_engine.sv:202,282–285`, `vdma/rtl/vdma_edge_tx.sv:123–125,235–247`). INFERRED safe as bounded pause with mappings held; not cancellation/drain. Sampling latency and mid-packet transitions need qualification. |
| IOMMU read fault | CONFIRMED: completion errors/timeouts quarantine (`vdma/rtl/vdma_engine.sv:217–229,290–311`). INFERRED H2C can fail safely while quarantine persists; exact root response UNVERIFIED. Retry requires mapping repair and safe tag lifetime. |
| IOMMU posted-write / CQ fault | CONFIRMED: posted path lacks per-write acknowledgement (`vdma/rtl/vdma_engine.sv:345–384`). INFERRED payload may be dropped while CQ succeeds, or CQ lost entirely. Mapping lifetime plus kernel fault notification required; no success guarantee from DMA status alone. |
| Ring wrap / full | CONFIRMED: masks, one-empty-slot CQ reservation and phase flip (`vdma/rtl/vdma_channel.sv:123–126,268,347–349`; host `libvdma/vdma.c:496–501,576–578`). Safe for compliant pointers; invalid-head/over-advance cases are I2. |
| 16-bit wrap | CONFIRMED: queue size max 32768, indices masked per ring, phase per CQ traversal (`libvdma/vdma.c:407–408,538,576–578`). No inevitable failure at command 65536. Cookies are only 16 bits, so reuse needs a live-command ledger/epoch. Timer age is modular 16-bit (`vdma/rtl/vdma_engine.sv:227–229`); default 9766 ticks fits, but parameter bounds and sustained event/scan starvation require tests. |
| Buggy/malicious host | CONFIRMED: descriptor validation and per-line lease checks exist (`vdma/rtl/vdma_channel.sv:128–138`; `vdma/rtl/vdma_ddr_lease.sv:9–24`), queue validation incomplete. Contained only to the function's mapped host memory/DMA-owned pages; same-session corruption/DoS remains. Kernel must hide raw control. |
| Buggy/malicious CQ | CONFIRMED/reproduced: arbitrary CQ metadata accepted (`libvdma/vdma.c:551–583`). Unsafe buffer/accounting trust; C3. |
| MSI loss / disabled MSI | CONFIRMED: event pending bits, no CQ rearm protocol (`vdma/rtl/vdma_edge_tx.sv:235–247`). Polling works; indefinitely sleeping IRQ consumer unsafe, and pending MSI may prevent idle; I4. |
| Surprise link down | CONFIRMED: all-ones diagnostic read marks dead, stop/close retain mappings (`libvdma/vdma.c:114–128,638–683`). Fast polling does no MMIO and cannot promptly discover loss (`:551–583`). UNVERIFIED physical reset/containment; use kernel removal/AER notification and bounded job timeout. |
| Completion timeout / delayed completion | CONFIRMED: quarantine and kill until engine reset (`vdma/rtl/vdma_engine.sv:225–239,290–311`). Contained within an epoch; unsafe tag reuse via current recovery, C1. Local idle is not proof no root completion exists. |
| DDR error / retirement | CONFIRMED: checked responses and per-line leases, partial work then zero-byte error (`vdma/rtl/vdma_channel.sv:257–258,322–344,442–445`; `vdma/rtl/vdma_ddr_lease.sv:126–170`). Contained from foreign/retired-page admission subject to service contract; destination invalid, no rollback. Lost responses/AFI reset need I5. |
| Concurrent channels | CONFIRMED: round-robin sharing and separate channel FSMs (`vdma/rtl/vdma_engine.sv:135–162,202–204,352–357,389–406`). Safe for independent buffers under existing handshakes; no same-buffer dependency fence or per-user isolation, I8. Shared reset affects both. |
| PCIe ordering, RO / IDO | CONFIRMED: same posted stream for data/CQ, TC and attributes zero in MRd/MWr headers (`vdma/rtl/vdma_engine.sv:345–384`, `vdma/rtl/vdma_edge_tx.sv:112–119`). Preserve same requester/TC, RO=0, IDO=0. Enable bits in config do not themselves set these TLP attributes. UNVERIFIED HIP MSI merge and host visibility of the CQ phase versus all other CQ words; test, do not assert 16-byte atomicity from one TLP. |
| CPU / DMA ordering | CONFIRMED: release fence before doorbell and acquire phase load (`libvdma/vdma.c:544–565`). INFERRED suitable only under a verified coherent-DMA architecture contract; C atomics/mlock are not portable cache maintenance. Kernel uses DMA APIs/barriers and MMIO accessors; see [DMA guide](https://docs.kernel.org/core-api/dma-api-howto.html). |
| ASPM / suspend-resume | CONFIRMED: config sampler captures bus/MPS/MRRS/BME/MSI, no link-power protocol (`vdma/rtl/vdma_edge_cfg.sv:37–49`); platform records PME wiring (`VIDEO_DMA_PLATFORM.md:76–78`). UNVERIFIED ASPM support/clock behavior. L0s/L1 latency alone is not corruption; stopped clocks and D-state/reset transitions require quiesce, retained-state rules and resume epoch checks. |

## Required second-descriptor-input contract

The following are **INFERRED design requirements**, not features in the snapshot.
The starting constraints are the host-only interface
(`vdma/rtl/vdma_engine.sv:37–105`), DMA-client lease authority
(`vdma/rtl/vdma_ddr_lease.sv:9–24`) and proposed prefetch retirement
(`VIDEO_DMA_V2_DESIGN.md:211–242`).

1. **One command authority.** The host creates a job with context/session,
   frame/plane identity, immutable mapped-buffer handles, offsets, lengths,
   capacities, access directions and DDR leases. The sequencer derives DMA
   only within those capabilities; it cannot invent host IOVAs or CQ addresses.
   An IOMMU domain is an outer boundary, not per-job authorization.
2. **Separate ingress identity.** Every accepted descriptor captures
   `{source, context, epoch, job_id, sequence, host_buffer, card_lease}` through
   tags/slots, DDR operations and retirement. Accept with ready/valid exactly
   once. Reset cancels an unaccepted offer; accepted offers stay accounted for.
   The producer must keep an offer stable under backpressure.
3. **One retirement owner.** Host-ring commands alone advance their SQ head.
   Sequencer micro-DMAs return status to a sequencer completion sink; the
   sequencer emits a host job completion only after required transfers/codec
   work commit. If a shared CQ is desired, version it with source/type/context
   and sequence fields; do not impersonate a host descriptor cookie or advance
   its SQ index for internal work.
4. **Reserve progress resources before acceptance.** Charge CQ/completion
   space, descriptor slots, reorder slots, tags and DDR-response credits to
   the accepted work. Reserve a control/fault reporting path when payload CQs
   are full. Bound speculative prefetch to published SQ entries and ring/page
   boundaries; never overwrite or refetch mutable accepted descriptors.
5. **Fair arbitration and dependencies.** Use bounded round-robin or weighted
   scheduling at descriptor/packet boundaries with quotas for source/context;
   never switch owners mid-packet. Keep C2H data before its completion in the
   same ordered posted stream. H2C completion requires DDR acknowledgement.
   Explicit job fences prevent encode-before-H2C and C2H-before-encode; handle
   overlapping DDR ranges by serialization or rejection.
6. **Ownership until acknowledged completion or cancellation.** Pins/IOVAs and
   leases remain valid across prefetch, stalls and retries. Neither a timeout
   nor omission of a CQE releases them. Revoke capabilities only after a drain
   acknowledgement covering host and sequencer work. Disabling host SQ fetch
   must not leave autonomous DMA running during close/unmap.
7. **Errors identify the affected transaction.** Report source/job/sequence,
   fault stage, committed progress and whether destinations are partial or
   unknown. Define local-job versus channel versus function-fatal faults.
   Abort the younger suffix through an explicit queue/job fault boundary (I6),
   invalidate codec references as necessary and prevent duplicate publication.
   A full/broken host CQ must not deadlock internal cleanup.
8. **Reset is a protocol across both producers.** Stop admissions and codec
   scheduling, acknowledge both sources stopped, drain/contain old transport
   and DDR work, then change epoch. Reject stale queued commands and old
   completions. Retain tag quarantine until transport recovery qualifies reuse
   (C1); epochs do not exist in the PCIe completion tag. Document channel reset
   versus job reset versus function reset and all shared-resource effects.
9. **CAPTURE starvation is normal backpressure.** The sequencer pushes only
   into host-posted capacities. Define output overflow and exact valid length,
   bounded buffering, drain/end-of-stream and stream cancellation. No host
   CAPTURE buffer means pause or a specified job error, never overwrite an
   earlier bitstream buffer. Keep codec state transitions distinct from raw
   copy completion.

## What a kernel driver still needs

These are **INFERRED acceptance requirements** grounded in C1–I8 and the
snapshot ABI (`libvdma/vdma.h:129–194`, `vdma/rtl/vdma_ctrl.sv:21–42`).

| Area | Required deliverable / gate |
| --- | --- |
| Reset and PCI lifecycle | Implement an acknowledged function reset and qualify FLR where supported; define hot-reset/PERST/slot-reset scopes. Wire probe/remove/shutdown, AER error_detected/slot_reset/resume and suspend/resume to one lifecycle. Prevent new DMA, stop both producers, fail jobs, synchronize IRQ/work and isolate/drain before freeing. [Linux PCI recovery](https://docs.kernel.org/PCI/pci-error-recovery.html) confirms the staged callback model. |
| Identity and ABI | Product identity, compatible version/feature negotiation, limit discovery, boot/session generation, reset cause and sticky fault state. Never infer “reset complete” from zero errors, nor a usable endpoint solely from vendor/device ID. |
| Buffers | DMA mask negotiation, coherent ring allocation, DMA-API payload mapping/sync, checked SG segmentation and mapping failures. Hold DMA-BUF/pinned-page references until device use ends. Enforce output capacity, plane offsets, valid-byte count and zeroed accessible padding. |
| Interrupts | Allocate actual MSI/MSI-X vectors with sharing/poll fallback; validate vector bindings, drain/rearm races, count/time moderation, errors and watchdogs. MSI-X is useful, not mandatory for two queues. |
| Multiple users | Kernel-owned queues and administrative registers, per-file/session jobs and DDR references, fair scheduling/quotas or explicit exclusive-open policy. No user-provided raw DMA addresses, unchecked cookies as pointers, or unprivileged reset of another context. |
| V4L2 integration | Implement vb2/m2m ownership, controls/formats/planes and timestamp propagation through a separate encode-job protocol. Support independent OUTPUT/CAPTURE progress, STOP drain with LAST, STREAMOFF cancellation and codec restart. Return each queued buffer exactly once with valid data or an error. [Stateful encoder contract](https://docs.kernel.org/userspace-api/media/v4l/dev-encoder.html) governs these user-visible semantics; raw DMA CQEs do not. |
| DDR lifecycle | Allocate/free/reclaim per context, track health/retirement and reference-frame dependencies, sanitize before reuse between users; preserve card health across function resets. A DMA-client-wide lease is insufficient application ownership. |
| Fault injection | Kill userspace, close during active DMA, reload driver, reset each stage, delay old completions across reuse, lose MSI, revoke mappings, fill rings, corrupt CQEs, race channels, retire DDR pages, and enter/exit supported power states. Keep physical trials separate from ordinary host checks. |

## Verification performed and limits

**CONFIRMED in this review:**

- `graphify query "GoblinDMA vdma host card split ring completion error reset VFIO robustness" --budget 1800` completed before snapshot searches.
- Snapshot host build with `cc -std=c11 -O2 -Wall -Wextra -Werror` of
  `libvdma/vdma.c`, `libvdma/vdma_model.c`, `libvdma/vdma-tool.c`: PASS;
  `./build/goblindma-review/vdma-selftest --selftest`: PASS (`selftest.log`).
- Same C flags for `host-adversarial.c` plus snapshot `vdma_model.c`: PASS;
  `./build/goblindma-review/host-adversarial`: all four targeted defects
  reproduced (`host-adversarial.log`). Includes the unmodified snapshot
  implementation to inject faulty CQ memory; no live backend is called.
- `iverilog -g2012 -s channel_adversarial` with `channel-adversarial.sv` and
  snapshot `vdma/rtl/vdma_channel.sv`, followed by `vvp`: PASS; three targeted
  behaviors reproduced (`channel-adversarial.log`). Descriptor validation is
  probed through an internal forced descriptor, not an end-to-end DDR write.
- Exact repeatable commands are in `run-offline-checks.sh`; it only builds
  and runs the snapshot model/unit probes in this directory.
- The existing RTL benches were inspected, not rerun. Their delayed-completion
  release before reset and the host model's immediate reset are explicit limits
  of the existing evidence. No claim that these probes reproduce physical PCIe
  corruption, qualify ordering, or validate a future prefetch implementation.
- No `make check`, Quartus build, hardware integration, VFIO open, PCI access,
  JTAG, I2C or persistent programming. Whole-repository checks were unnecessary
  for a snapshot review and could write outside the authorized output directory.
- No live project code was changed; only review artifacts/probes were added.
  No graph rebuild was performed: the authoritative project source is unchanged.

## Verdict

**INFERRED:** keep the split—host-owned authorization and buffer lifetime,
card-owned DMA execution and codec sequencing—but do not ship this snapshot
as a robust consumer interface. The blocker is a missing acknowledged lifetime
boundary, compounded by trusted CQ metadata and ignored unmap failures, not
insufficient descriptor throughput. A second descriptor input is sound only
with source/session identity, bounded host-granted authority, a single
retirement policy and reset covering both producers. Prefetch can make page
segments economical, and partial younger raw copies can be acceptable inside
unpublished exclusive buffers; neither justifies silent command loss, blind
codec replay, or releasing mappings before cancellation is established.

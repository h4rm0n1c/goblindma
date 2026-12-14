# GoblinDMA register block (125 MHz)

Status (2026-11-14): `goblindma_ctrl` and the full DMA top level `goblindma_top` pass
the system simulation. In it, the host driver does everything over MMIO
TLPs through the root-port model. Not in the platform image yet; never on
the card. Spec: [GOBLINDMA_SPEC](GOBLINDMA_SPEC.md) section 6. Review:
[GOBLINDMA_REVIEW](GOBLINDMA_REVIEW.md) F1 and F2. Engine:
[GOBLINDMA_ENGINE](GOBLINDMA_ENGINE.md).

## Files

| File | Role |
| --- | --- |
| `hardware/goblindma/rtl/goblindma_ctrl.sv` | request executor, BAR2 registers, BAR0 Avalon-MM master, completion builder, control crossing |
| `hardware/goblindma/rtl/goblindma_top.sv` | `goblindma_core` + `goblindma_ctrl`; ports: HIP Avalon-ST 256, DDR line port, BAR0 master |
| `hardware/goblindma/constraints/goblindma_ctrl.sdc` | the two mirror crossings |
| `tests/goblindma/goblindma_engine_tb.sv` | system bench, now through `goblindma_top` and MMIO |
| `tests/goblindma/goblindma_hip_bfm.sv` | new `mmio_write32` / `mmio_read` (exact values, captured data) |

## Inbound request rules

| Request | Answer |
| --- | --- |
| Write, 1 DW, First BE 1111 | executed (BAR2 register or one BAR0 Avalon write) |
| Any other write | dropped, `CTRL_COUNTERS.dropped` +1 (posted: nothing owed) |
| Read, 1 to 16 DW, any byte enables | one successful completion with the addressed DWs; zero where nothing is mapped |
| Read, more than 16 DW | one Completer Abort without data, `CTRL_COUNTERS.ca` +1 |

Byte Count and Lower Address follow the byte enables. This includes the
zero-length read: 1 DW with First BE 0000 has Byte Count 1. The completion
leaves as 1 to 3 finished 256-bit beats: a 3DW header, a pad DW when Lower
Address bit 2 is 0, then the data. The 250 MHz edge only forwards them.

There are no read side effects, so a debugger or `hexdump` on BAR2 is
harmless. The host library still uses 32-bit volatile accessors (F1.6).

## BAR0 (F2)

Each DW becomes one Avalon-MM access, in order, one at a time, with all byte
enables set.

- **Timeout:** an access with no response after `AVM_TIMEOUT` (255) cycles
  is abandoned and counted in `BAR0_TIMEOUTS`.
  - A read returns `0xffffffff` in its completion.
  - A write is dropped.
  - A slow or stuck slave therefore delays a completion by at most about
    2 µs per DW. It can never leave the host without one: the Gen3 freeze
    record.
- **Late responses:** a read that was accepted and then abandoned still owes
  a response. Avalon-MM returns responses in order, so the next responses
  belong to the abandoned reads first. The block counts them (`stale`) and
  discards them, and a late answer is never taken as another read's data.
- **Limit:** a slave that accepts a read and never answers leaves `stale`
  above zero. Every later BAR0 read then times out. That is the safe
  failure, and `BAR0_TIMEOUTS` shows it.

## Register map (BAR2)

The register map is written out in full in the header of `goblindma_ctrl.sv`.
Summary:

| Offset | Register | Access |
| --- | --- | --- |
| 0x000 | `ID` = `"GDMA"` (0x414d4447; "VDMA" 0x414d4456 in images built before 2026-11-15) | RO |
| 0x004 | `VERSION` 1.0 | RO |
| 0x008 | `CAPS`: channels 2, tags 32, MPS and MRRS codes, BME | RO |
| 0x00c | `BUSDEV` | RO |
| 0x010 | `CTRL`: [1:0] enable, [9:8] channel reset, [16] engine reset | RW |
| 0x014 | `STATUS`: idle, engine idle, error codes, quarantined, usable tags | RO |
| 0x018 | `STRAY_EVENTS` | RO |
| 0x01c | `CTRL_COUNTERS`: dropped writes, Completer Aborts | RO |
| 0x020–0x030 | edge counters, credit snapshot | RO |
| 0x034 | `BAR0_TIMEOUTS` | RO |
| 0x100 + 0x40·ch | ring bases, sizes, MSI (+0x00..0x18) | RW while the channel is disabled |
| +0x20 / +0x24 | `SQ_TAIL` / `CQ_HEAD` doorbells | RW |
| +0x28 / +0x2c / +0x30 | `ERROR` (code, cookie), `SQ_HEAD`, `CQ_TAIL` | RO |

- **Resets:** setting a channel's reset bit, or the engine reset, also
  zeroes that channel's doorbells. A driver therefore cannot leave a stale
  tail that the channel would act on after reset (the bench hit this once).
- **Writes while enabled:** a ring-configuration write while the channel is
  enabled is dropped and counted.

## v1.5 register and reset contract (2026-11-15)

This section supersedes the register map above where they differ. It closes
review findings C1, C2, I2, I4, I5 and M1
([GOBLINDMA_REVIEW_2026-11-15](GOBLINDMA_REVIEW_2026-11-15.md)) and is the
contract the host library and the software card model implement. VERSION is
`0x0001_0005` (1.5). A library refuses any other major version, a minor
version below 5, or a FEATURES word missing bits 0..3.

**Principle.** A local reset (channel or engine) is acknowledged only once the
hardware has proven that nothing from before it can still arrive: every read
completed or timed out, every DDR access answered, every granted packet sent.
What cannot drain is a *hard fault* and needs a link-level reset (hot reset or
link down), which resets the whole DMA including the tag pool.

### New global registers (RO)

| Offset | Name | Contents |
| --- | --- | --- |
| 0x038 | `FEATURES` | [0] acknowledged resets, [1] sticky channel faults, [2] configuration and doorbell checks, [3] DDR counters, [4] DDR ECC CSR registers (0x054..0x068), [5] 2.5 extension block, [6] platform event MSI (`EVENT_MSI`, 0x06c), [11:8] MSI vectors usable (4), [23:16] descriptor bytes (32), [31:24] CQ entry bytes (16) |
| 0x03c | `RESET_STATUS` | [3:0] channel 0 reset generation, [7:4] channel 1, [11:8] engine. Each counts (mod 16) completed resets |
| 0x040 | `DDR_LINES` | lines accepted on the DMA's DDR line port (wraps) |
| 0x044 | `DDR_STALL` | 200 MHz cycles with a line offered and not accepted |
| 0x048 | `DDR_ACTIVE` | 200 MHz cycles with either channel moving data |
| 0x04c | `LEASE` | [15:0] page-lease lookups, [31:16] lease refusals (platform lease adapter) |
| 0x050 | `FASTPATH_STALL` | 200 MHz cycles the lease adapter offered a line to the DDR fast path and it was not accepted |
| 0x054 | `ECC_CONTROL` | DDR controller CSR 0x130: [0] ECC, [1] auto-correction, [4] ECC interrupt enabled |
| 0x058 | `ECC_STATUS` | CSR 0x131: [0] SBE sticky, [1] DBE sticky, [2] correction dropped, [15:8] SBE count, [23:16] DBE count, [31:24] dropped count, all since configuration |
| 0x05c | `ECC_ERROR_ADDR` | CSR 0x132: controller-local address of the latest SBE or DBE |
| 0x060 | `ECC_DROPPED_ADDR` | CSR 0x133: address of the latest dropped correction |
| 0x064 | `ECC_CONFIG` | CSR 0x134: controller configuration (read-only context) |
| 0x068 | `ECC_READER` | [15:0] completed sweeps, [16] valid (at least one sweep), [17] a CSR read timed out (sticky until reset) |
| 0x06c | `EVENT_MSI` | RW [4:0] vector, [8] enable (reset 0, off); RO [16] platform event queue non-empty, [31:24] MSIs requested (wraps). A write with other bits set, or with [8] set and a vector at or above FEATURES[11:8], is dropped and counted in `CTRL_COUNTERS[15:0]`. While enabled, each rising edge of (queue non-empty AND enable) requests one MSI on the vector, so enabling with records queued interrupts at once. The host drains the platform event queue (BAR0 `0x30c`/`0x400`/`0x314`, [control ABI](https://github.com/h4rm0n1c/x930613-board-reference/blob/main/docs/CONTROL_ABI.md)) until it is empty; only the next empty-to-non-empty change interrupts again. Requests made while MSI or Bus Master Enable is off are dropped, not held (2.5 step 6) |

Counters are free running; software takes differences.

### New channel register (RO)

`+0x34 FAULT`: [3:0] code, [7:4] channel state when it happened,
[8] hard, [31:16] cookie of the descriptor in progress (0 if none).

| Code | Meaning | Kind |
| --- | --- | --- |
| 0 | none | |
| 1 | invalid configuration at enable: SQ or CQ size outside 1..15, ring base not 4 KiB aligned, MSI vector not below FEATURES[11:8] | soft |
| 2 | SQ_TAIL doorbell outside the ring | soft |
| 3 | CQ_HEAD doorbell outside the ring, or moved past entries the card has not written | soft |
| 4 | DDR watchdog: DDR accesses outstanding and no DDR progress for ~10 ms | hard |
| 5 | posted-write watchdog: a packet waited ~50 ms for the posted stream with bus mastering on | hard |

A soft fault stops the channel like an error (nothing new starts, everything
outstanding drains) but posts no CQ entry, because the rings may be the
thing that is wrong. A channel reset clears it. A hard fault freezes the
channel; a channel or engine reset is never acknowledged for it.

### CTRL (0x010) semantics

- `[1:0]` enable. A channel starts a descriptor only while enabled, not
  resetting and not faulted. Clearing enable starts nothing new; the current
  descriptor finishes.
- `[9:8]` channel reset request (level). On its 0 → 1 edge the channel aborts:
  it fetches nothing new, drains every outstanding read (to completion or
  timeout), DDR access and granted posted packet, and posts no CQ entry for the
  aborted descriptor (a CQ entry already being written finishes). It then clears
  SQ_HEAD, CQ_TAIL, the phase, ERROR and a soft FAULT, and increments its
  reset generation. While the request stays 1 the channel stays idle. Writing a
  reset bit still zeroes that channel's doorbell registers, and doorbell writes
  are ignored (counted as dropped) until the request is cleared, so a late
  CQ_HEAD from before the reset cannot fault the fresh ring.
- `[16]` engine reset request (level). On its 0 → 1 edge both channels reset as
  above. The engine generation increments once both have and the engine is
  quiescent: no live tag, posted stream and edge idle, no kill and no MSI
  pending. It never clears the tag quarantine.
- While a reset request is high the channel does not check its doorbells
  (the request zeroes them in the same mirrored word, a cycle before the
  channel's abort is registered).

### Ordering guarantees

- **Reset acknowledgement.** The engine counts posted packets it accepts;
  the edge counts posted packets it puts on `tx_st` (mirrored to 200 MHz).
  When a channel enters reset it freezes the accepted count; its generation
  increments only once the edge count has reached it. So every data row and
  CQ entry the channel wrote is on the link before any completion that can
  show the new generation, and a CQ entry can never land in a ring the host
  has already re-initialised (verified in simulation by stalling TX with a
  finished descriptor's writes still in the edge).
- **Register reads.** A register-read completion waits for the posted
  headers already queued in the edge when it reaches the head (PCIe: a
  completion must not pass a posted write). A read therefore flushes the
  DMA writes issued before it. Later posted packets do not delay it. With
  Bus Master Enable off the wait is skipped (queued writes cannot leave and
  completions must still be served), so the flush holds only while BME is on.
- **Start.** Doorbell registers hold whatever was last written (or the reset
  value 0). A value outside the ring raises FAULT 2 or 3 at enable, so the
  start sequence is the acknowledged engine reset, which zeroes them.

### Tags

- A read that **times out** or **breaks progress order** (a completion for the
  wrong offset, a malformed or poisoned completion) stays quarantined until a
  link-level reset. Its completion may still be in flight, and reusing the tag
  could match it to a new request. Starvation (status 5) therefore needs a
  link-level reset.
- A read **ended by an Unsupported Request or Completer Abort** completion is
  finished: no further completion can arrive for it. Its tag returns to the
  pool once the owning channel has drained it. So an unmapped host buffer
  (IOMMU fault, answered with UR or CA) costs a descriptor error, not tags.

### Host protocol

1. **Attach:** check ID, VERSION, FEATURES and CAPS before writing anything.
2. **Start:** request an engine reset and wait for the engine generation to
   change (allow at least 250 ms: one completion timeout plus the DDR
   watchdog), then clear the request. Only then enable bus mastering and the
   channels. No acknowledgement means the handle is uncertain: keep every
   mapping and stop.
3. **Channel reset:** record the channel's generation, set its reset bit
   (enable clear), wait for the generation to change, clear the reset bit. Only
   after the acknowledgement may the host reuse ring entries or treat the
   submitted descriptors as finished. They are all failed: the host reports
   them aborted exactly once. Rings and buffers stay mapped until then.
4. **Completion entries** are checked against the host's ledger of submitted
   descriptors before anything is released (finding C3).
5. **MSI:** one interrupt per CQ entry with the interrupt flag or an error
   status. Use it as a hint only: after a wakeup, poll; before sleeping, poll
   again. A vector must be below FEATURES[11:8] and below the number of vectors
   the host enabled.

## Crossing

Two `word_mirror_cdc` words: control 125 → 200 and status 200 → 125.

- **Control word:** carries the configuration, enables, resets and both
  doorbells together. The engine sees one coherent snapshot: a doorbell can
  never arrive before the enable or ring base it depends on, and a channel
  reset arrives together with its zeroed doorbells. Doorbells are values,
  not events, so a skipped intermediate value is harmless.
- **Engine reset:** v1.5 makes it a request bit in the control word, not a
  reset: `engine_rst_n` follows `rst200_n` (link reset) only. The engine
  answers through `RESET_STATUS`.
- **Constraints** (`goblindma_ctrl.sdc`): the toggles' first stages are cut, and
  each bundled word is relaxed to ±100 ns and held to a 2 ns net delay. This
  is the same convention as the edge.

## Simulation

`scripts/sim-goblindma-engine.sh`: 5 configurations, all passing.

- **New phase 0** (registers and BAR0):
  - ID, VERSION, CAPS (MPS/MRRS codes for each configuration), BUSDEV and
    STATUS after reset;
  - 120 random BAR2 reads of 1–16 DW with random byte enables, data
    compared against the written configuration;
  - 17 DW and 64 DW reads: Completer Abort;
  - a partial-BE write and a 2-DW write, both dropped and both counted;
  - 60 BAR0 writes and 60 BAR0 reads of 1–16 DW against the Avalon-MM
    model (random waitrequest, latency 1–12);
  - a late read (answer after twice the timeout), then a normal read that
    must get its own data;
  - a stuck-waitrequest read and write;
  - `BAR0_TIMEOUTS` exactly +4.
- **Then every engine phase, driven only through registers:** ring
  programming, enable, a ring-base write while enabled (dropped), doorbells,
  channel and engine resets. Error codes, `CQ_TAIL`, `STATUS`, edge counters
  and stray events are all read back over MMIO.
- **The model checks** every completion's fields: status, Byte Count, Lower
  Address, length, completer and requester ID, framing.

Mutations: 14 planted bugs in `goblindma_ctrl.sv`, all caught in the default
configuration.

| Mutation | Caught by |
| --- | --- |
| completion pad inverted | model: `tx_st_empty` |
| Byte Count ignores Last BE | model: Byte Count |
| Lower Address without the First BE offset | model: Lower Address |
| partial-BE writes executed | register read-back |
| ring-configuration lock removed | ring base written while enabled |
| channel reset keeps the doorbells | stale tail after reset: wrong CQ entry |
| late BAR0 response not tracked | late data taken by the next read |
| last beat `empty` 0 | model: `tx_st_empty` |
| engine reset not propagated | `STATUS` after the engine reset |
| Completer Abort sent as success | model: over-length read status |
| CAPS MPS/MRRS fields swapped | CAPS check |
| completer ID zero | model: completer ID |
| multi-DW read repeats the first address | BAR2 data compare |
| BAR0 read timeout not counted | `BAR0_TIMEOUTS` exactly +4 |

## Standalone fit

`GOBLINDMA_FIT_TOP=top scripts/build-goblindma-edge-fit.sh`: the whole DMA (edge,
engine, register block), every port registered in its domain, virtual pins,
5SGSMD5K1F40C1, compile only. Evidence: `build/vdma-top-fit.KWD1Vh`. Worst
slack in ns over all four corners:

| Seed | 250 setup | 200 setup | 125 setup | Worst hold | Net delay | Skew | ALMs: top (edge / engine / ctrl) |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | +0.671 | +0.485 | +1.982 | +0.024 | +1.103 | +1.662 | 6,251 (1,380 / 3,429 / 1,442) |
| 2 | +0.832 | +0.354 | +2.119 | +0.018 | +1.152 | +1.673 | 6,275 (1,339 / 3,509 / 1,427) |
| 3 | +0.853 | +0.582 | +1.820 | +0.016 | +1.158 | +1.662 | 6,291 (1,377 / 3,487 / 1,427) |

- **Recovery and removal** pass in every domain.
- **Memory:** 23 M20K.
- **Crossings:** 347 paths 125 → 200 and 136 back. These are exactly the
  two mirror words, and all of them are in the net-delay report.
- **Unconstrained paths:** only the wrapper's virtual pins.
- **Worst paths:** still the engine's single-cycle event and quarantine
  logic at 200 MHz.
- **Size:** the register block is about 1.4k ALMs. Most of it is the 16-DW
  read buffer, the 768-bit completion buffer and the two mirrors' held and
  destination words. It is small next to Intel's DMA (about 16.4k ALMs),
  which the whole 6.3k-ALM top replaces.

## Open before hardware

1. ~~HIP regeneration and platform integration~~: done in source,
   [GOBLINDMA_PLATFORM](GOBLINDMA_PLATFORM.md). The HIP is Avalon-ST 256,
   BAR0 and BAR2 are 64 KiB each, and the BAR0 master drives the platform
   slaves.
2. ~~The host library~~: libgoblindma, [GOBLINDMA_HOST](GOBLINDMA_HOST.md).
   It is selftested against a software model only.
3. **On the card:** BAR sizes as enumerated, and BAR0 timeouts against the
   real platform slaves.


## DDR ECC registers (2026-11-15)

- **Source.** `ddr_ecc_csr_reader` (afi_clk) polls the EMIF controller's
  read-only CSR slave, generated with `CTL_CSR_CONNECTION=EXPORT`.
  - It reads words 0x130..0x134 one at a time, about every 0.3 ms
    (65536 AFI cycles), from the end of calibration.
  - Each sweep commits as one snapshot. Words of one snapshot are read within
    a few cycles of each other, not atomically, so a counter can move
    between them.
- **Path to the host.** The snapshot reaches BAR2 through the existing status
  `word_mirror_cdc`, so it needs no new crossing or constraint.
- **What it replaces.** The JTAG master `if_csr_m0` (design rule 6).
  `scripts/read-ddr-ecc-csr.py` still works on the standalone DDR bring-up
  images, which keep JTAG.
- **Reading it.** `goblindma-tool --inspect` prints a decoded `ECC` line when
  FEATURES[4] is set.
- **Status.** Simulated (Icarus and Verilator: reader bench, engine bench
  BAR2 readback).
  - **CONFIRMED on the card** (`0CzORQ`, 2026-11-15): control `0x13`, config
    `0x000a0000`, DBE count 4 and last address `0x01ffefb6` equal the
    2026-10-13 JTAG snapshot. SBE was 58 since configuration. The reader is
    valid with no timeout, and the counts did not change during DMA.
  - Not yet checked: counts moving during an ECC march run.

## 2.5 line-port batching and arbitration counters (2026-11-19)

Steps 1 and 2 of the [plan](GOBLINDMA_PLAN.md), in one build. VERSION
becomes `0x0001_0006` and FEATURES[5] announces an extension block at BAR2
`0x800`. Every v1.5 offset and meaning is unchanged; a v1.5 client attaches
as before and runs the v1.5 arbitration, because batching is off at reset.

| Offset | Register | Meaning |
|---|---|---|
| 0x800 | EXT_ID | `"G25X"` (0x58353247) |
| 0x804 | EXT_VERSION | 1 |
| 0x808 | EXT_LENGTH | 0x100 bytes |
| 0x80c | EXT_CAPS | [0] batching, [1] arbitration counters; [5] role lane |
| 0x810 | POLICY (RW) | [0] batching enable; reset 0 (v1.5 alternation) |
| 0x814 | BATCH_LINES (RW) | H2C weight, 1..128, reset 4; writing also sets C2H weight for existing software |
| 0x818 | IDLE_LIMIT (RW) | 0..255 cycles the owner may fail to get a line accepted while the other channel offers; reset 8 |
| 0x81c | EXT_REJECTS | [15:0] refused writes in the block |
| 0x828 | ROLE_BATCH_LINES (RW) | role weight, 1..128 accepted lines; reset 4 |
| 0x82c | C2H_BATCH_LINES (RW) | C2H weight override, 1..128; reset 4 |
| 0x860 | ROLE_LINES | accepted role lines, 32-bit wrapping counter |
| 0x864 | ROLE_WAIT | cycles role offers but is not accepted while open, 32-bit wrapping counter |
| 0x840..0x85c | counters | SWITCHES, WR_LINES, BOTH_OFFER, BOTH_ACTIVE, GAP_CH0, GAP_CH1, HOLD, LIMIT_SWITCHES |

Policy writes are taken only while both channels are disabled and idle, and
only in range with reserved bits zero; anything else is dropped and counted
in EXT_REJECTS. The policy crosses to 200 MHz in the existing control
mirror word and is quasi-static while the engine runs. A link-level reset
returns it to the defaults.

Counters are free-running 32-bit counts at 200 MHz (the DDR AFI clock),
carried in the existing status mirror, so one read is one coherent sample.
The host takes deltas. GAP_CHn counts cycles a channel is active and offers
no line: descriptor fetch, PCIe completions not yet back (H2C) or response
space (C2H). It is the counter aimed at the unexplained 4 KiB duplex case.

Arbitration (`goblindma_line_arbiter`, instantiated by the engine) visits
H2C, C2H and role in that order. POLICY[0]=0 selects per-line round robin;
otherwise each gets its weight in accepted lines before the next offering
client. An owner without a line loses its turn after IDLE_LIMIT cycles when
another offers; a downstream-stalled offered line retains its turn. The
registered role select drives the 512-bit H2C/role write-data mux. With no
role traffic, the DMA selection remains the 2.5 arbitration path. The original eight counters
continue to describe the two DMA channels; role line/wait counters are
separate.

For continuously offering clients and a ready downstream, a role waits at
most H2C+C2H accepted-line cycles; the conservative bound including empty
DMA owners is H2C+C2H+2*IDLE_LIMIT+4 cycles. Downstream backpressure extends
cycle waits, so this is not a bound on an unavailable DDR service. The role
keeps the port when no DMA client offers. Read and write owner queues are
independent (512 and 2048 entries), with registered heads. C2H consumes only
its own ordered read responses and retains its channel credit accounting.
Role flush blocks role grants and discards its old ordered responses and
reports until its outstanding count reaches zero; DMA continues through the
same lease. The shell retains its ready-latency-2 role boundary.

`goblindma_set_line_weights(v, h2c, c2h, role)` sets all three weights while
DMA is stopped. Set the policy before the weights, because the existing
policy setter writes BATCH_LINES and therefore both DMA weights. Start
applies role weight 4 unless the caller chose weights. The tool's duplex
policy accepts `H2C,C2H,ROLE,IDLE` as well as `v15` and `BATCH,IDLE`.
The shell's role lookup counter now counts role lines issued into the shared
lease (including cache hits); refusals count role lines refused by lease
admission, including writes, independently of other fast-path errors.

Host: `goblindma_set_line_policy()` (after attach, before start) and
`goblindma_arb_counters()`, both `-ENOTSUP` without the extension. Without a
call, `goblindma_start()` applies the default, batch 4 / idle 8.
`goblindma-tool --duplex BDF BYTES CHUNK same|other v15|BATCH,IDLE` sets the
policy and prints `GOBLINDMA_ARB` deltas over the timed interval.

### On the card (image `1H2ej2`, 2026-11-19, CONFIRMED)

Source commit `dab7358`; evidence `20261119-goblindma-25-batch-1H2ej2-load-run`.
Load clean (Gen3 x8 held), reset trial 60 rounds PASS, 36/36 duplex runs PASS
with both regions compared. Both directions at once, 16 MiB, MB/s
H2C / C2H, min-max of three:

| Chunk, bank | v15 | Batch 4, idle 8 | Batch 8, idle 8 |
|---|---|---|---|
| 4 KiB, other | 736-765 / 814-866 | 1144-1201 / 1653-1726 | 1129-1131 / 1630-1639 |
| 4 KiB, same | 734-776 / 810-882 | 1143-1150 / 1648-1660 | 1130-1133 / 1634-1639 |
| 1 MiB, other | 963-1019 / same | 2291-2348 / 2313-2375 | 2094-2112 / 2112-2130 |
| 1 MiB, same | 813-845 / same | 2182-2311 / 2182-2333 | 2095-2119 / 2119-2131 |

- v15 mode equals `0CzORQ`. One direction at a time is unchanged
  (16 MiB: 4 KiB 1222-1227 / 1936-1972, 1 MiB 2825-2854 / 3460-3468).
- At 1 MiB, v15 switches once per line (1.0 lines per switch); batch 4 gives
  4.1 and batch 8 gives 8.1. This confirms the turnaround explanation.
- At 4 KiB, v15 already averages 2.2 lines per switch, and H2C has no line
  to offer for about 1.56M cycles per run, so 4 KiB is H2C line-supply limited.
- Few batches end at the limit (4 KiB, batch 8: 1,326 of 25,748), so batches
  mostly end because the owner runs dry. Ready-line storage (2.5 step 3) is
  the next lever.
- The controller-bench prediction (INFERRED beforehand) held:
  - 1 MiB, batch 4: simulated 2174-2278 / 2192-2295, measured 2291-2348 / 2313-2375.
  - 4 KiB: simulated 1062 / 1634, measured 1144-1201 / 1653-1726.
- Batch 4, idle 8 is best in every case. It is the library default
  (user decision 2026-11-19): the card still resets to v15, and
  `goblindma_start()` applies batch 4 / idle 8 on 2.5 images unless the
  caller set a policy with `goblindma_set_line_policy()` (enable 0 selects v15).

## Phase C extension registers (EXT_VERSION 2)

Design: [GOBLINDMA_PHASE_C_DESIGN.md](GOBLINDMA_PHASE_C_DESIGN.md). Additive
to the 2.5 block; every earlier offset keeps its meaning. EXT_LENGTH becomes
0x300. An image announces each part in EXT_CAPS: [2] descriptor prefetch,
[3] sequencer input, [4] stop record (`0x1f` with all of C1-C3).

| Offset | Register | Meaning |
|---|---|---|
| 0x810 | POLICY (RW) | [0] batching; [9:8] prefetch for channels 1/0; [17:16] sequencer input for channels 1/0, refused unless that channel has a valid grant; [20] sequencer ports driven by the BAR2 test producer. Allowed mask `0x0013_0301` |
| 0x820 + 0x10·ch | CURSORS | [15:0] fetch, [31:16] issue (SQ index) |
| 0x824 + 0x10·ch | QUEUE | [3:0] descriptors queued |
| 0x880 + 0x20·ch | STOP | +0 [0] valid, [15:8] generation, [18:16] status, [19] the stopping error was a sequencer descriptor's; +4 SQ_HEAD at the stop; +8 [15:0] issued end, [31:16] fetched end |
| 0x900 + 0x80·ch + 0x20·g | GRANT g (RW, g 0..3) | +0 [0] valid, [15:8] context; +4 epoch; +8/+c host base (4 KiB aligned); +10/+14 host end (exclusive, aligned); +18 card base page [19:0]; +1c card end page [20:0] (exclusive) |
| 0xa00 | TP (RW) | test producer descriptor: +0/+4 host, +8 card, +c length, +10 {cookie, flags}; +14 [7:0] context, [9:8] grant, [12] channel, [17:16] source; +18 epoch, +1c job, +20 sequence |
| 0xa24 | TP_GO | write: offer the TP descriptor once; read: [7:0] go, [15:8] taken, [23:16] cancelled |
| 0xa40 + 0x20·ch | SEQ_STATUS | +0 [15:0] test sink records, [31:16] offers refused at the port; +4 [2:0] last record status, [18:16] last refusal reason (1 grant, 2 context/epoch, 3 format, 4 host range, 5 card range); +8 bytes; +c [7:0] context, [17:16] source; +10 epoch, +14 job, +18 sequence |

Grant writes are taken only while that channel is disabled and idle, with
the low address bits zero; otherwise dropped and counted in EXT_REJECTS.
The valid bits are registers (reset to invalid by a link-level reset); the
words are stored in RAM (an engine copy read at 200 MHz and a readback
copy), so a reset clears validity but not the stored words, and a grant
word reads back the last value written.
The test sink fields describe the last record the BAR2 test sink took
(POLICY[20]); the refusal count and reason count every refusal on the port.

Sequencer sink status: 0 ok, 1 descriptor, 2 completion, 3 timeout, 4 DDR
(as the CQ status codes), 5 starved, 6 aborted by a reset, 7 refused at the
port. Each offer the port takes gets exactly one record. An error in a
sequencer descriptor stops the channel like a host error (ERROR register,
STOP[19] set), but writes no CQ entry and raises no MSI; the host sees it by
the channel's stopped state. A channel reset ends every accepted sequencer
descriptor with status 6 before the reset is acknowledged.

The test producer offers the descriptor once per GO write, while it is
selected; the offer stays until the port takes it or a reset of that
channel or the engine (or deselection) cancels it. The host must not change
the TP registers until `taken` or `cancelled` has moved.

Host: `goblindma_seq_grant()`, `goblindma_set_seq()` (applied by
`goblindma_start()`), `goblindma_seq_status()`, `goblindma_tp_offer()`.

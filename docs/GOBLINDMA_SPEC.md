# GoblinDMA engine specification (v0.2 draft)

**Name (2026-11-15).** GoblinDMA is the engine's internal name; until
2026-11-15 it was `vdma` (RTL `vdma_*`, `libvdma`, `vdma-tool`, docs
`VIDEO_DMA_*`). Drivers and user-facing tools take the name of the project
that uses the engine (GoblinAV1 for ours). Evidence directories, build
directories and logs from before the rename keep the old names, and the
BAR2 `ID` register changed from "VDMA" to "GDMA" at the rename.

Status (2026-11-14): **specification only; no RTL.** v0.2 applies the
adversarial review in [GOBLINDMA_REVIEW](GOBLINDMA_REVIEW.md) (section 12
lists the changes; where they conflict with earlier sections, section 12
wins). This replaces Intel's
Gen3 AVMM DMA (`altpcieav_256_app` + `dma_control`) and our gate/mailbox
layer. [LEAN_DMA](LEAN_DMA.md) covers the evidence and the Stratix V framing.

Evidence labels follow AGENTS.md. Throughput and size figures below are
targets or inferences unless marked otherwise.

## 1. Purpose and model

The card is a Linux AV1 encoder. Raw frames go in, compressed bitstream comes
out, and reference frames stay in card DDR. This is the shape of the Linux
V4L2 memory-to-memory "stateful encoder" interface (OUTPUT queue: raw frames;
CAPTURE queue: bitstream). Commercial encoder cards use the same host-memory
ring pattern underneath: submission and completion rings plus doorbell
registers (general knowledge; vendor specifics not yet verified).

Layers:

| Layer | v1 | Later |
| --- | --- | --- |
| Bus | This engine: two DMA channels, rings in host memory | Card-initiated bitstream push (section 9) |
| Host driver | Userspace library over VFIO (as today) | V4L2 stateful encoder kernel driver |
| Application | FFmpeg encoder plugin | GStreamer element |

This DMA layer only moves bytes between host memory and card DDR. Encode
commands sit on a separate queue that the encoder spec will define. In v1 the
host sequences them per frame: frame in (H2C), encode, bitstream out (C2H).
At frame rates the extra round trip costs microseconds per frame.

## 2. Requirements

- **Bandwidth.** 4K60 4:2:0 frames are 0.75 GB/s at 8 bit and 1.5 GB/s with
  16-bit storage (arithmetic). Bitstream is far smaller. Target ≥ 3 GB/s per
  direction, so card DDR bandwidth stays free for the encoder. DDR3 is
  1600 MT/s × 64 data bits, 12.8 GB/s peak (CONFIRMED configuration,
  CONFIGURATION_AND_DDR.md), and motion search will consume most of it.
  **Superseded 2026-11-16:** the product target is 1080p60 8-bit (user
  decision): 187 MB/s in, ≤ 1.25 MB/s out. The encoder needs about 1 GB/s of
  DDR in total ([AV1 BUDGET](https://github.com/h4rm0n1c/fpga-av1-encoder-research/blob/main/applications/av1/BUDGET.md)). v1.5 meets this
  with 4× headroom even at the measured duplex worst case, so the engine is
  frozen at v1.5 and the v2 design is parked as reference.
- **Size.** Intel's DMA today (split seed 2 fit, `catapult-diag.wmdhUi`,
  CONFIRMED report):

  | Block | ALMs | Registers | M20K |
  | --- | --- | --- | --- |
  | `altpcieav_256_app` | 11,561 | 20,942 | 51 |
  | `dma_control` | 2,866 | 3,603 | 8 |
  | BAR2 interconnect (`mm_interconnect_1`) | 2,003 | 3,123 | 0 |

  That is about 16.4k of the design's 34.4k ALMs. Target: ≤ 4,000 ALMs in
  total, of which ≤ 1,500 in the 250 MHz domain, and ≤ 24 M20K.
- **Timing.** Close at 250 MHz without a partition lock or a seed search.
- **Safety.** Fail closed. Every outstanding read is accounted for, so a
  channel can be proven idle and reset without resetting the card. The
  current gate cannot do this.
- **Linux only**, with the IOMMU on (VFIO now, kernel DMA API later).

## 3. Host contract (the source of the size savings)

1. **Addresses are IOVAs** the host maps through the IOMMU. A buffer is one
   contiguous IOVA range. VFIO maps any user buffer contiguously in IOVA
   space, so no scatter lists are needed in v1.
2. **Alignment.** Buffer start is 4 KiB-aligned. Length is a multiple of
   256 bytes (the card reports the valid byte count for bitstream).
3. **Card side.** Card addresses are DDR byte addresses inside pages the
   allocator has granted to the DMA client. The existing page-ownership and
   admission checks stay.
4. **Rings** live in host memory, are 4 KiB-aligned and hold a power-of-two
   number of entries.

Consequence: every data packet we send or receive has its payload at DW4 of
the first beat. This removes the variable shifters of a general engine
(Stratix V framing rules in LEAN_DMA.md, from vendor source):

| Packet | Header | Address bit 2 | Pad | Payload starts |
| --- | --- | --- | --- | --- |
| Our MRd completions | 3DW | 0 (aligned requests, RCB-aligned splits) | yes | DW4 |
| Our MWr below 4 GiB | 3DW | 0 | yes | DW4 |
| Our MWr at or above 4 GiB | 4DW | 0 | no | DW4 |

PCIe requires 3DW headers below 4 GiB, so both header forms are needed. Both
still land the payload at DW4.

## 4. Channels and rings

Two channels with identical formats: **H2C** (host to card DDR, frames) and
**C2H** (card DDR to host, bitstream). Each channel has one submission queue
(SQ) and one completion queue (CQ), both in host memory, NVMe style:

- the host writes descriptors, then writes the SQ tail doorbell;
- the card fetches new descriptors with ordinary reads, using the same read
  path as H2C data, so completions again land at DW4;
- the card writes CQ entries with a phase bit. The host polls memory and
  never reads card registers on the fast path. MSI is optional, per CQ;
- the host returns CQ space by writing the CQ head doorbell.

Ring descriptors are not written over MMIO. That keeps the inbound request
path down to single-DW register accesses (section 6), which matters given the
Gen3 BAR0 4 KiB-copy hang history.

### Descriptor (32 bytes, little endian)

| Offset | Field | Notes |
| --- | --- | --- |
| 0x00 | `u64 host_iova` | 4 KiB-aligned |
| 0x08 | `u64 card_addr` | DDR byte address, 4 KiB-aligned, client-owned pages |
| 0x10 | `u32 length` | bytes, multiple of 256, ≤ 64 MiB |
| 0x14 | `u16 flags` | bit 0: interrupt on completion (an error entry always interrupts); others zero |
| 0x16 | `u16 cookie` | returned in the CQ entry |
| 0x18 | `u64 reserved` | zero |

### Completion entry (16 bytes)

| Offset | Field | Notes |
| --- | --- | --- |
| 0x00 | `u32 bytes` | bytes transferred (C2H: valid bitstream bytes) |
| 0x04 | `u16 cookie` | |
| 0x06 | `u16 status` | 0 ok; nonzero values in section 8 |
| 0x08 | `u16 sq_head` | card's SQ head after this descriptor |
| 0x0a | `u16 flags` | bit 0: phase |
| 0x0c | `u32 reserved` | |

## 5. Data movement

**H2C (card reads host memory).**

- Requests are MRd of the negotiated Max Read Request Size (typically
  512 B), aligned to that size. They never cross 4 KiB.
- 32 tags. The reorder buffer is 32 × 512 B = 16 KiB, eight 256-bit M20K
  rows per 256 B. A tag is issued only when its buffer slot is free; endpoints
  advertise infinite completion credits, so this is the only completion flow
  control.
- Completions may split at RCB boundaries and arrive out of order across
  tags. Each completion writes its rows at tag × 16 + byte offset / 32.
- A per-tag byte counter marks a tag complete. Rows release to DDR in
  request order.
- Target latency budget: 32 × 512 B covers about 2 µs of round trip at
  8 GB/s (INFERRED adequate for Gen3 x8; measure).

**C2H (card writes host memory).**

- Requests are MWr of the negotiated Max Payload Size (typically 256 B),
  never crossing 4 KiB.
- Data comes from the DDR side through a dual-clock FIFO. A packet is sent
  only when the full payload is buffered, so the TX stream never stalls
  mid-packet.
- The CQ entry write follows the last data write of its descriptor on the
  same posted queue, so PCIe ordering guarantees the data is visible first.

**TX arbitration** (one packet at a time on the 256-bit TX stream), in
priority order: completions for register reads, CQ writes, descriptor
fetches, C2H data, H2C read requests. Each request checks the HIP's
`tx_cred_*` limits for its class before issue.

## 6. Inbound requests (registers)

The BAR2 DMA register window accepts only 32-bit, single-DW MRd and MWr.
Anything else gets a defined answer and never stalls the RX stream:

- other writes are dropped and counted;
- other reads complete with Completer Abort.

BAR0 platform control is unchanged.

| Offset | Register | Access |
| --- | --- | --- |
| 0x000 | `ID` = `"GDMA"`, `VERSION` | RO |
| 0x008 | `CAPS`: channels, max tags, MPS/MRRS seen | RO |
| 0x010 | `CTRL`: per-channel enable, reset | RW |
| 0x014 | `STATUS`: per-channel idle, error, outstanding tags | RO |
| 0x100 + 0x40·ch | `SQ_BASE_LO/HI`, `SQ_SIZE` | RW (channel disabled) |
| 0x10c + 0x40·ch | `CQ_BASE_LO/HI`, `CQ_SIZE`, `CQ_MSI_VECTOR` | RW (channel disabled) |
| 0x120 + 0x40·ch | `SQ_TAIL` doorbell | WO |
| 0x124 + 0x40·ch | `CQ_HEAD` doorbell | WO |
| 0x128 + 0x40·ch | `ERROR`: code, cookie, address | RO, clear on reset |

Doorbells cross to the engine clock as single toggled events with the value.
The other registers sit on the 125 MHz control clock (clock split).

Implemented (2026-11-14) in `hardware/goblindma/rtl/goblindma_ctrl.sv`, with the F1/F2
rules from the review. The 1-DW-only rule above is superseded: reads of
1–16 DW complete, longer reads get CA, and BAR0 goes to an Avalon-MM master.
The full map, including counters, `BUSDEV` and `BAR0_TIMEOUTS`, is in
[GOBLINDMA_CTRL](GOBLINDMA_CTRL.md). Doorbells cross in the same mirror word
as the configuration, so the engine always sees one coherent snapshot.

## 7. Clock domains (Microsoft-image shape)

| Domain | Clock | Contents |
| --- | --- | --- |
| PCIe edge | HIP coreclkout 250 MHz | RX parse (fixed DW4 data, header decode, completion row writes); TX packet former and arbiter; credit check; tag-complete flags |
| Engine | DDR AFI 200 MHz | descriptor processing, request scheduling, tag allocation, reorder release, DDR line path, C2H packetiser, CQ writer |
| Control | board 125 MHz | registers, error state, events (platform_control) |

Crossings:

- the reorder buffer and C2H staging RAM are true dual-clock M20Ks;
- request descriptors (200 → 250) and tag-done events (250 → 200) cross in
  small async FIFOs;
- registers and doorbells use the existing word and toggle crossings.

Gen2 x8 option: the same 256-bit HIP interface runs at 125 MHz, giving
4 GB/s raw, still above the target. The design is clock-agnostic, so it
remains a fallback if Gen3 timing or link stability regress.

## 8. Errors and recovery

| Status | Cause |
| --- | --- |
| 1 | descriptor invalid (alignment, length, card page not owned) |
| 2 | completion error (UR or CA status, or poisoned) |
| 3 | completion timeout (per tag, 50 ms default) |
| 4 | DDR error from the line path |
| 5 | starved: quarantined tags hold every tag or all completion space; recover with an engine reset ([GOBLINDMA_ENGINE](GOBLINDMA_ENGINE.md)) |

- An error stops that channel at the failing descriptor. It writes one CQ
  entry with the status and latches `ERROR`. That entry raises the channel's
  MSI (when enabled) whatever the descriptor's interrupt flag, so a driver
  sleeping on the interrupt sees the stop.
- Status 2 also covers a malformed completion and a completion out of
  progress order (F7). Tags involved in status 2 or 3 are quarantined until
  an engine reset (F4), so each error lowers the usable tag count.
- Outstanding tags are tracked until each one completes or times out.
  `STATUS.idle` asserts only when none remain. That is the quiescence proof
  the current gate lacks.
- The host then resets the channel (`CTRL.reset`) and resubmits. The rest of
  the card is untouched.
- Bus Master Enable off: the engine stops issuing. Late completions for its
  tags are still absorbed and counted.

## 9. Deferred (not v1)

- **Card-initiated bitstream push.** The encoder appends to a host bitstream
  ring without host involvement per frame, using the same C2H packetiser.
- Scatter lists, for kernel-driver buffers that are not IOVA-contiguous.
- More channels, if multiple encode sessions need them.
- MSI-X.

## 10. Verification plan

1. Unit simulation (Icarus and Verilator, in `make check`): RX parse, TX
   former, reorder buffer, tag accounting, descriptor and CQ formats.
2. A system testbench with a host-memory and root-port model at TLP level on
   the Stratix V Avalon-ST interface. It extends the `pcie_sv_if_rx`
   testbench's random framing and covers:
   - random completion splitting and reordering;
   - credit starvation;
   - errors and timeouts;
   - BME toggling.
   Status (2026-11-14): the root-port/HIP model exists,
   `tests/goblindma/goblindma_hip_bfm.sv`, self-tested by
   `scripts/sim-goblindma-hip-bfm.sh` (in `make check`, Verilator only because it
   uses associative arrays). It covers:
   - RX framing with the pad rule and readyLatency 3;
   - a completer that splits at RCB 64/128 within MPS 128/256/512,
     interleaves tags, withholds and releases tags late, and injects UR/CA;
   - read data taken at request time (a later posted write may legally pass a
     read, so the DUT must not depend on either order);
   - random BAR0/BAR2 requests of 1 to 116 DW with any byte enables, 3DW and
     4DW, checked for completion fields and data;
   - messages and unsupported types;
   - a TX monitor (readyLatency 3, pad, empty, 4 GiB header rule, 4 KiB,
     MPS/MRRS, tag reuse, `ko_cpl_spc` CplH/CplD accounting);
   - a `tl_cfg` rotation.

   The self-test drives `pcie_sv_if_rx` as the reference and passes in all 3
   MPS/RCB settings. 8 deliberate violations each raise exactly one model
   error (CplD overcommit raises two, for the two over-limit reads). 4
   planted model bugs are caught: unaligned split, RX pad swap, TX pad swap,
   wrong Byte Count. Not yet covered: BME toggling, link-down, and the
   CQ-after-data ordering check, which needs the DUT's descriptor map.
   The edge RTL (`hardware/goblindma/rtl`) passes `scripts/sim-goblindma-edge.sh`
   against this model; see [GOBLINDMA_EDGE](GOBLINDMA_EDGE.md) for coverage,
   mutation results and the changes from review section 2. The engine
   passes `scripts/sim-goblindma-engine.sh` (model + edge + engine + DDR model +
   host ring driver, 5 configurations, all error paths, starvation and engine
   reset); see [GOBLINDMA_ENGINE](GOBLINDMA_ENGINE.md).
3. Synthesis/fit against the size and 250 MHz targets, unlocked, at several
   seeds. Pass at every tested seed is the bar.
4. Hardware, after explicit approval of a volatile JTAG load: register
   access, then H2C/C2H loopback through DDR, then throughput.

## 11. Open items to verify before RTL

- ~~Ready latency~~ **settled:** `readyLatency 3` on both `rx_st` and `tx_st`
  (vendor source, Quartus 25.1 `altera_pcie_sv_hip_ast/pcie_sv_port.tcl`).
- `tx_cred_*` **partly settled:** these report *available* credits, sampled
  from the core. A sent TLP shows up in them only about 10 clocks later, so
  the issuer must count its own in-flight TLPs. Intel's chaining-DMA example
  does exactly this (`altpcierd_npcred_monitor.v`, `CRED_LAT = 10`; vendor
  source). Measure the exact lag in the generated HIP before relying on 10.
- Root complex RCB on our host (64 or 128 B). Either keeps payload at DW4.
- MPS and MRRS the host actually grants (read from `tl_cfg_ctl`).
- Vendor-card details in section 1 (NETINT NVMe transport, Xilinx QDMA)
  before citing them anywhere beyond background.

## 12. Changes from the review (v0.2)

The main session checked each review claim against its cited source; each
item carries its evidence label.

1. **Register reads are never aborted for normal widths (review F1,
   critical).** Serve MRd of 1 to 16 DW successfully, with correct Byte Count
   and Lower Address for the byte enables. Only longer reads get Completer
   Abort, and the RX stream never stalls. Section 6's "other reads complete
   with Completer Abort" is withdrawn. Evidence: the 2026-11-11 host freeze
   was Intel's BAR0 master aborting reads wider than 1 DW (STATUS.md,
   `altpcieav_dma_rxm.sv:265`, CONFIRMED-in-source/sim).
2. **The edge serves BAR0 too (F2).** The AVMM HIP's BAR0 master goes away
   with it. BAR0 platform control is reached through the same register path,
   including 4DW requests if the BAR is placed above 4 GiB (INFERRED).
3. **Outstanding reads are capped by the completion buffer (F3).** The Low
   requestor preset gives CplD 760–773 and CplH 192–195 (CONFIRMED,
   `pcie_sv_parameters_common.tcl:64-67`). A 512 B read needs 32 CplD and up
   to 8 CplH credits at a 64 B RCB, so about 23 tags fit, not 32. The cap is
   computed from `ko_cpl_spc_*`, and the HIP completion-buffer overflow flag
   is wired to `STATUS`.
4. **Timed-out tags are quarantined (F4).** A tag that timed out is never
   reused until a link or edge reset; otherwise a late completion would
   corrupt another frame. Channel reset does not release quarantined tags.
5. **Credits (F5).** The `tx_cred_*` buses are probably limits, not
   available counts (the `tx_cons_cred_sel` description is CONFIRMED;
   semantics UNVERIFIED). Intel's `npcred_monitor` is only built for 64- and
   128-bit interfaces (CONFIRMED, `altpcied_sv_hwtcl.sv:405`), so it is not a
   256-bit precedent. v1 relies on the HIP's own `tx_st_ready` backpressure,
   latches the credit buses into `STATUS` for observation, and settles the
   gating on the card.
6. **The DW4 rule is checked, not assumed (F6/F7).** The HIP's received-
   completion pad rule rests on community evidence (RIFFA) and on vendor
   transmit-side code. Every completion's actual layout is checked, and a
   mismatch is an error status, never silent data. The offset is a
   compile-time parameter. The reorder row address comes from Byte Count,
   with the progress check in the 200 MHz engine. The first card test is a
   known-pattern H2C read.
7. **Ordering (F8–F10).**
   - CQ writes travel in the same posted FIFO as C2H data.
   - MSI can overtake a CQ write, so the driver re-polls the CQ after an
     interrupt.
   - `tl_cfg` carries no MSI address (CONFIRMED,
     `altpcierd_tl_cfg_sample.v:134-147`), so MSI goes through the HIP's
     `app_msi_req`.
   - Doorbells are latest-value-wins.
8. **Correction to the review (F16).** The line-fabric async FIFO Gray
   pointers are constrained in `scripts/build-catapult-diag.sh` (net delay
   and skew), not under `hardware/platform/constraints/`. New async FIFOs
   need the same per-instance constraints. The exact SDC option spelling is to
   be checked in the first fit.

Edge microarchitecture: adopt the review's section 2 as the starting design.
It has three TX sources, two RX sinks, a fixed 128-bit offset through a hold
register (no shifters), at most three LUT levels per stage (INFERRED until a
fit), and 14 of 24 M20Ks in simple dual-port mode. Re-read the Stratix V M20K
mixed-clock limits before writing the RTL.

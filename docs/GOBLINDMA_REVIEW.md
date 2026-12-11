# GoblinDMA spec v0.1: adversarial review and 250 MHz edge design

Status (2026-11-14): review of [GOBLINDMA_SPEC](GOBLINDMA_SPEC.md) v0.1. Offline
work only: no RTL, no fit, no simulation was run for this review. Nothing here
has been observed on our card.

Labels: CONFIRMED (file and line read for this review), VENDOR-DOC,
PCIE-SPEC (section numbers are from memory unless stated), INFERRED,
UNVERIFIED. Vendor paths are relative to
`<quartus-install>/ip/altera/altera_pcie/`:

- `SV/` = `altera_pcie_sv_hip_ast/`
- `ED/` = `altera_pcie_hip_ast_ed/`
- `CD/` = `altera_pcie_hip_ast_ed/example_design/verilog/chaining_dma/`
- `RIFFA/` = `<corpus>/repos/riffa/fpga/riffa_hdl/`

## 1. Review findings

Severity: **Critical** (host freeze, hang or silent corruption is likely),
**High** (plausible under normal use), **Medium** (corner case or wasted
effort), **Low**.

### Summary

| # | Topic | Severity | Verdict |
| --- | --- | --- | --- |
| F1 | Register window: non-single-DW reads get Completer Abort | Critical | Change: serve reads up to 16 DW |
| F2 | "BAR0 platform control is unchanged" | High | Wrong: the BAR0 master disappears with the AVMM HIP |
| F3 | 32 tags x 512 B vs the HIP completion buffer | High | Exceeds the buffer; cap outstanding reads |
| F4 | Timed-out tags are freed | Critical | Late completion corrupts a reused slot; quarantine |
| F5 | `tx_cred_*` "report available credits"; Intel "does exactly this" | High | Semantics unverified; the cited code is not in the 256-bit example |
| F6 | Completion payload "always at DW4" | High | Holds for a compliant root complex only if the HIP pads on Lower Address; unproven on card; must be checked per TLP |
| F7 | Row address from "byte offset" | Medium | Underspecified; use the Byte Count field, not Lower Address |
| F8 | CQ write "follows on the same posted queue" | High | True only if structurally in-band; the listed arbiter priority breaks it |
| F9 | MSI ordering | High | MSI can overtake the CQ write; lost wake-up |
| F10 | Doorbells as "single toggled events with the value" | High | Back-to-back doorbells can lose or tear a value |
| F11 | BME-off and quiescence | Medium | Incomplete definition of "idle" and of what stops |
| F12 | 3DW/4DW table | Low | Correct; add MRd and per-packet decision |
| F13 | Fixed-priority TX arbitration | Medium | Starves H2C; simplify to three sources |
| F14 | CQ overflow and descriptor checks | Medium | Missing rules |
| F15 | `tx_st_empty` and mid-packet valid | Medium | Encoding unverified |
| F16 | `async_fifo.sv` crossings have no SDC | Medium | Add scoped constraints before reuse at 250 MHz |
| OK | 32 tags without extended tags; descriptor-then-doorbell order; 4 KiB rule; zero-length reads; store-and-forward C2H | — | Fine, see section 1.3 |

### 1.1 Findings that change the spec

**F1. Register reads wider than one DW must not be aborted. (Critical)**

- Claim (section 6): only single-DW MRd/MWr are accepted; "other reads
  complete with Completer Abort".
- Why it is wrong: this repeats the behaviour that froze the host on
  2026-11-11. The project record says Intel's Gen3 AVMM BAR0 master completes
  only 1-DW reads and aborts wider ones, a Python `mm[:]` copy of BAR0 issued
  wide loads, the endpoint died and the host froze (auto-memory
  `hang-safety.md`, recorded there as CONFIRMED in Intel source and Icarus; not
  re-checked for this review). A userspace VFIO mapping will meet `memcpy`,
  `hexdump`, debuggers and 64-bit accessors again.
- What CPUs emit (INFERRED from x86 behaviour, plus the record above):
  `readl`/32-bit `mov` gives a 1-DW MRd with First BE 1111. `readb`/`readw`
  give 1 DW with a partial First BE. A 64-bit load gives a 2-DW MRd. SSE, AVX
  and AVX-512 loads from an uncached mapping can give 4, 8 and 16 DW. A CPU
  cannot issue one load wider than 64 bytes. The exact split is chipset
  dependent: UNVERIFIED on our host.
- A Completer Abort is not a hang by itself, but the root complex returns
  all-ones and may log Received Target Abort. Whether our host's firmware
  escalates that is UNKNOWN. Intel's failure mode may also have been a missing
  completion rather than the abort; the record does not separate the two.
- Spec change:
  1. Reads of 1 to 16 DW complete successfully with the addressed registers
     (zeros for unmapped offsets). One completion, since 64 B never exceeds
     the minimum Max Payload Size of 128 B (PCIE-SPEC 2.2.2).
  2. Byte Count and Lower Address are computed from First/Last BE, including
     the zero-length read (length 1, BE 0000: Byte Count 1) (PCIE-SPEC
     2.3.1.1 and 2.2.5).
  3. Reads longer than 16 DW get one Completer Abort completion without data
     and a counter. Never assert `cpl_err` for these.
  4. Writes: 1 DW with BE 1111 is executed. Anything else is dropped and
     counted, as in the draft. This is safe because writes are posted.
  5. The completion is built in the 125 MHz domain as ready-made 256-bit beats
     (section 2.6), so the variable 96/128-bit shift for `addr[2] = 1` never
     reaches the 250 MHz edge.
  6. Host library rule: volatile 32-bit accessors only; never `memcpy` a BAR.

**F2. BAR0 does not stay "unchanged". (High)**

- Claim (section 6): "BAR0 platform control is unchanged."
- Why it is wrong: today BAR0 is served by the Avalon-MM master inside Intel's
  AVMM HIP application (`altpcieav_dma_rxm.sv` per the project record;
  INFERRED from that record, file not re-read). Moving to
  `altera_pcie_sv_hip_ast` removes it. Every BAR arrives on `rx_st` with
  `rx_st_bar` one-hot at sop (CONFIRMED port, `SV/pcie_sv_port.tcl:230`).
- Spec change: the inbound request path serves BAR0 and BAR2 through one
  request FIFO with a BAR bit, and the 125 MHz side presents BAR0 as an
  Avalon-MM master to `platform_control`. F1 applies to BAR0 as well. If a BAR
  is 64-bit and placed above 4 GiB, inbound requests carry 4DW headers; the
  parser must take the address from DW3 and the write data from DW4 or DW5.

**F3. 32 tags x 512 B exceeds the HIP completion buffer. (High)**

- Claim (section 5): a tag is issued when its reorder slot is free;
  "endpoints advertise infinite completion credits, so this is the only
  completion flow control".
- Evidence: the HIP exports its completion space as `ko_cpl_spc_header[7:0]`
  and `ko_cpl_spc_data[11:0]` and offers an overflow flag `rxfc_cplbuf_ovf`
  (CONFIRMED `SV/pcie_sv_port.tcl:148-154`). The "Low" preset gives about
  CPLD = 760 to 773 credits (12.2 to 12.4 KiB) and CPLH = 192 to 195
  (CONFIRMED `SV/pcie_sv_parameters_common.tcl:64-67`; "Minimum" gives at most
  809 and 202, lines 58-61; "High" and "Maximum" give 16 to 128, lines 72-82).
  32 x 512 B needs 1024 data credits. With RCB 64 a 512 B read can return 8
  completions, so 32 tags can need 256 header credits. Both exceed the buffer.
  RIFFA limits outstanding reads by exactly these two values (CONFIRMED
  `RIFFA/translation_altera.v:174-175`, `RIFFA/recv_credit_flow_ctrl.v:78-104`).
  Intel's example has a module for the same purpose (CONFIRMED
  `CD/altpcierd_cpld_rx_buffer.v` header comment).
- The overflow needs `rx_st_ready` to be low while completions arrive. If the
  edge never deasserts ready, the buffer drains at 8 GB/s raw against a
  7.9 GB/s line and should stay near empty (INFERRED). That is an argument,
  not a proof, and section 2 keeps a ready fallback for the request FIFO.
- Spec change: the engine admits a read only while outstanding
  CplD <= `ko_cpl_spc_data` and outstanding CplH <= `ko_cpl_spc_header`,
  counting each read as `ceil(bytes/64)` headers. With "Low" that is about
  23 tags of 512 B. Generate the HIP with "Low" or "Minimum" and with
  `track_rxfc_cplbuf_ovf_hwtcl = 1`; latch the flag as a fatal error. The
  2 µs latency budget then supports about 6 GB/s instead of 8 (arithmetic on
  the draft's own model), still above the 3 GB/s target.

**F4. A timed-out tag must never be reused. (Critical)**

- Claim (section 8): outstanding tags are tracked "until each one completes or
  times out"; idle asserts when none remain; late completions are "absorbed
  and counted".
- Why it is wrong: after a timeout the tag is free, the channel is reset and
  the tag is issued again. A late completion for the old request then matches
  the new one and its data is written into the new slot. That is silent frame
  corruption. Five-bit tags leave no room for a generation number.
- Spec change: a timeout quarantines the tag. The edge disarms it (late data
  is dropped and counted), and it is not reissued until the edge itself is
  reset by link-down, hot reset or a full engine reset. `CAPS`/`STATUS` report
  the number of usable tags. A channel reset does not return quarantined tags.
- Related: with `hip_tag_checking_hwtcl = 1` (the default) the HIP runs its
  own completion tag check and allows up to 64 tags (CONFIRMED
  `SV/pcie_sv_parameters.tcl:192-198`,
  `SV/altpcie_sv_hip_ast_hwtcl.v:1361`). What it does with a tag it considers
  timed out, and whether it has its own timer, is UNVERIFIED. Keep it enabled
  as a second barrier and test tag reuse in the first on-card run.
- The 50 ms default is inside the range PCIe allows (PCIE-SPEC 2.8: not
  below 50 µs, default range 50 µs to 50 ms). The timer should follow Device
  Control 2 (value and disable) if `tl_cfg` exposes it; the vendor sampler
  only takes Device Control from index 0 bits 31:16 (CONFIRMED
  `CD/altpcierd_tl_cfg_sample.v:134`). The low half of index 0 is UNVERIFIED.
- Drive `cpl_pending` while any tag is outstanding (CONFIRMED port
  `SV/pcie_sv_port.tcl:1331`). Do not drive `cpl_err` in v1: it raises AER
  messages whose effect on our host is UNKNOWN.

**F5. The credit plan rests on an unverified reading of `tx_cred_*`. (High)**

- Claim (section 11): the signals "report available credits", lag by about
  10 clocks, and "Intel's chaining-DMA example does exactly this".
- Evidence against:
  - The optional port `tx_cons_cred_sel` is described as selecting the "tx
    credit consumed HIP counter value" (CONFIRMED
    `SV/pcie_sv_parameters.tcl:139-144`). The default output is therefore the
    other half of a limit/consumed pair, that is the credit *limit*, a running
    modulo counter (VENDOR-DOC, Stratix V user guide wording from memory).
    LEAN_DMA.md already says "credit limits"; the two documents disagree.
  - The chaining DMA with `altpcierd_npcred_monitor` is instantiated only for
    64- and 128-bit interfaces (CONFIRMED `ED/altpcied_sv_hwtcl.sv:405`). The
    256-bit branch uses `altpcierd_ast256_downstream` (line 485), which has no
    credit logic and ties `rx_st_mask` to 0 (CONFIRMED
    `ED/altpcie_simple_downstream_apps/altpcied_ep_256bit_downstream.v:116`).
    Other instances in the same file tie `tx_cred` to all ones (lines 617 and
    748). `CRED_LAT = 10` is a default parameter of legacy code (CONFIRMED
    `CD/altpcierd_npcred_monitor.v:39`), not a Stratix V measurement.
  - RIFFA runs on this HIP family without reading `tx_cred_*` at all
    (CONFIRMED: no match in `RIFFA/*.v`).
- Consequence: the HIP most likely gates on credits itself and holds
  `tx_st_ready` low (VENDOR-DOC from memory; UNVERIFIED). Application-side
  checking is then an optimisation against head-of-line blocking, not a
  correctness requirement. An endpoint whose completions wait behind a blocked
  posted write does not deadlock a compliant root complex (INFERRED).
- Spec change: v1 sends without an application credit gate. The edge latches
  `tx_cred_*`, `tx_cred_fcinfinite` and `tx_cred_fchipcons` into status
  registers. The first on-card run decides the semantics: monotonic modulo
  counters mean limits; values that fall and recover mean available credits.
  Section 2.5 gives a gate for limit semantics that has no lag problem.

**F6. "Payload always at DW4" needs a per-TLP check and a card test. (High)**

- Claim (section 3): every completion for our reads has a 3DW header,
  Lower Address bit 2 = 0, a pad and payload at DW4.
- What holds:
  - Completions always use 3DW headers (PCIE-SPEC 2.2.9).
  - Requests start on 512 B boundaries. A compliant root complex splits only
    at multiples of its RCB, 64 or 128 B (PCIE-SPEC 2.3.1.1). Every completion
    therefore starts at a multiple of 64 B and has Lower Address[5:0] = 0.
    Descriptor fetches of 32 B at 32 B alignment never cross an RCB boundary
    and return one completion with Lower Address[4:0] = 0.
  - Max Payload Size limits completion size but not its alignment.
- What is not established:
  - That the HIP pads *completions* on Lower Address bit 2. The vendor 256-bit
    example only receives requests (CONFIRMED
    `altpcied_ep_256bit_downstream.v:255-261`, pad decision on the request
    address). The completion rule comes from RIFFA alone (CONFIRMED
    `RIFFA/rxc_engine_classic.v:165`, `wInsertBlank = ~wAddr[2]`): community
    evidence, never observed on our card.
  - A wrong pad cannot be detected from framing: for payloads that are a
    multiple of 8 DW, the eop beat and `rx_st_empty` are identical with and
    without the pad (arithmetic: 3 or 4 DW in the last beat both occupy two
    qwords).
  - Zero-length reads and 4 KiB crossings do not arise: the engine issues
    neither (PCIE-SPEC 2.2.7 forbids the crossing).
- Spec change: the edge accepts a completion into the reorder RAM only if
  status is Successful, the tag is armed, Lower Address[4:0] = 0, length is a
  multiple of 8 DW, Byte Count[4:0] = 0 and the rows fit the slot. Anything
  else is dropped whole, counted, and reported as a channel error. The pad
  position (DW3 or DW4) is a compile-time parameter. The first on-card test is
  a known-pattern H2C read compared DW for DW.

**F7. Derive the row address from Byte Count. (Medium)**

- Claim (section 5): rows are written at "tag x 16 + byte offset / 32".
- Problem: the spec does not say where the offset comes from. Lower Address
  has 7 bits and wraps every 128 B. A per-tag running pointer at 250 MHz is a
  read-modify-write loop with a forwarding hazard for back-to-back
  completions of one tag.
- Spec change: `first_row = request_rows(tag) - ByteCount / 32`. Byte Count is
  the number of bytes still to come including this completion (PCIE-SPEC
  2.3.1.1). `request_rows` is written once at issue. The edge reports each
  completion as an event `{tag, first_row, rows, last, error}`. The 200 MHz
  engine keeps the running count and fails the channel on a gap, overlap or
  duplicate. Completions of one request arrive in address order (PCIE-SPEC
  2.3.1.1), so the engine check is a simple equality.

**F8. CQ-after-data must be structural. (High)**

- Claim (section 5): the CQ write "follows the last data write of its
  descriptor on the same posted queue".
- Problem: section 5 also lists "CQ writes" above "C2H data" as separate
  arbiter inputs. Two inputs with priority are not one queue: a CQ entry can
  be granted while the last data packets still sit in the staging FIFO. The
  host would then read a bitstream buffer that is not complete.
- PCIe itself is fine: posted requests do not pass each other when Relaxed
  Ordering and ID-based Ordering attributes are clear (PCIE-SPEC 2.4.1).
- Spec change: one posted-write stream. The engine pushes data packets and CQ
  entries into the same FIFO in the required order; the edge cannot reorder
  them. Attr bits are always 0. For H2C the CQ entry is pushed only after the
  DDR write of the last row is acknowledged.

**F9. MSI can overtake the CQ entry. (High)**

- Claim (section 4): "MSI is optional, per CQ".
- Problem: the HIP sends MSI itself on `app_msi_req`
  (CONFIRMED ports `SV/pcie_sv_port.tcl:1072-1076`). `tl_cfg` carries the MSI
  control word only, not the MSI address or data (CONFIRMED
  `CD/altpcierd_tl_cfg_sample.v:134-147`), so the edge cannot send the MSI
  in-band behind the CQ write. The order of an `app_msi_req` MSI relative to
  `tx_st` packets inside the HIP is UNVERIFIED. If the MSI arrives first, the
  driver finds no new entry and sleeps: a lost wake-up.
- Spec change:
  1. Raise `app_msi_req` only after the CQ write's eop beat was accepted on
     `tx_st`, and hold it until `app_msi_ack`.
  2. Make the protocol safe regardless: a write to `CQ_HEAD` that leaves
     entries unconsumed re-raises the MSI (NVMe-style level behaviour), and
     the driver re-checks the phase bit after enabling the interrupt.
  3. MSI is also gated by Bus Master Enable (PCIE-SPEC 7.5.1.1).

**F10. Doorbell crossing can lose or tear a value. (High)**

- Claim (section 6): doorbells cross "as single toggled events with the
  value".
- Problem: a second doorbell write before the first toggle is acknowledged
  either changes the held value under the synchroniser or produces no second
  edge. The engine then sees a torn tail or misses the last one and stalls.
- Spec change: latest-value-wins handshake. The source holds `pending_value`
  and a busy flag; while busy, new writes only update `pending_value`; on
  acknowledge the source resends if `pending_value` differs from what was
  sent. Doorbells are absolute indices, so dropping intermediate values is
  correct. The engine rejects a tail outside the ring.

**F11. Quiescence and BME need precise definitions. (Medium)**

- Claim (section 8): `STATUS.idle` asserts when no tags remain; with BME off
  "the engine stops issuing".
- Gaps:
  - Idle must also cover requests queued but not yet sent, a packet in the TX
    former, and events still crossing. Otherwise a reset races a request that
    is about to leave.
  - BME off must stop CQ writes, C2H data and MSI as well as reads, at a
    packet boundary. Completions for register reads continue (they are not
    bus-master requests). An error CQ entry cannot be delivered then; the
    `ERROR` register is the only report.
  - Link-down and hot reset void every tag and may change the bus number. The
    edge resets itself from the HIP reset status and reloads the requester ID
    from `tl_cfg` index 0xF (CONFIRMED
    `CD/altpcierd_tl_cfg_sample.v:147`).
- Spec change: `idle = no armed tags, no quarantine pending, all edge FIFOs
  empty, TX former idle, event FIFO empty`, each term synchronised into the
  control domain.

**F12. 3DW/4DW rule: correct, complete it. (Low)**

- Requesters must use the 32-bit format below 4 GiB (PCIE-SPEC 2.2.4.1). The
  table should add MRd (4DW above 4 GiB, no payload) and say the choice is per
  packet, since a buffer may straddle 4 GiB.
- TX alignment matches the vendor example: a 3DW header with address bit 2
  clear is followed by a pad DW (CONFIRMED
  `altpcied_ep_256bit_downstream.v:429-454`). The 4DW case is by the same
  rule (INFERRED; the example sends only completions).
- Compute `addr[63:32] != 0` in the 200 MHz engine and pass one bit.

**F13. Arbitration: three sources, round-robin. (Medium)**

- Strict priority with H2C read requests last starves H2C whenever C2H is
  busy. With F8 the edge has three sources only: register completions, the
  posted-write stream, read requests. Use completions first, then round-robin
  between the other two.

**F14. Missing ring rules. (Medium)**

- The card must reserve a CQ slot before it starts a descriptor; otherwise a
  slow host overflows the CQ.
- Descriptor checks should include `length != 0`, no wrap of
  `host_iova + length`, and reserved fields zero.
- Requests use min(MRRS, 512 B) and min(MPS, 256 B). Linux hosts often set
  MRRS to 4096 and many client root ports use MPS 128 (INFERRED).
- Tags for descriptor fetches come from the same pool and count against F3.

**F15. TX framing details to confirm. (Medium)**

- `tx_st_empty` for a last beat with 4 valid DW: qword counting gives 2. The
  vendor example's table is inconsistent with qword counting (CONFIRMED
  `altpcied_ep_256bit_downstream.v:456-463`, where 2 DW maps to 2 and 4 DW to
  1). UNVERIFIED which the HIP expects, or whether it uses the header length.
- The vendor TX code registers `tx_st_ready` twice and gates on the delayed
  copy (CONFIRMED `CD/altpcierd_cdma_ast_tx.v:241-242`), consistent with
  `readyLatency 3` (CONFIRMED `SV/pcie_sv_port.tcl:270`). Whether valid may
  drop between sop and eop while ready is high is UNVERIFIED; the
  store-and-forward rule makes it moot.

**F16. `async_fifo.sv` has no timing constraints. (Medium)**

- No SDC file references its Gray pointers (CONFIRMED: no match for
  `async_fifo` or `gray` in `hardware/platform/constraints/`). The module is
  untracked and new. Section 2.7 gives the constraints.
- Its read side derives `fetch` from a pointer comparison and `rd_ready` in
  one cycle, and its write side computes `wr_free` through Gray-to-binary plus
  a subtract (CONFIRMED `hardware/platform/rtl/async_fifo.sv:68-92,102-104`).
  Both are fine at 200 MHz and for 5-bit pointers. At 250 MHz with 256-bit
  data and 10-bit pointers they are the likeliest failing paths (INFERRED).

### 1.2 Smaller notes

- Poisoned TLPs (EP bit) and `rx_st_err`: a poisoned completion is status 2;
  a poisoned write is dropped; `rx_st_err` is fatal for the edge.
- Unknown TLP types (messages, I/O, locked reads) must be consumed to eop and
  counted. A default branch that waits is a hang.
- Gen2 fallback at 125 MHz on the same 256-bit interface: plausible,
  UNVERIFIED for this HIP configuration.

### 1.3 Checked and fine

- 32 tags need no Extended Tag enable: 5-bit tags are always valid
  (PCIE-SPEC 2.2.6.2). `extend_tag_field_hwtcl` defaults to "32"
  (CONFIRMED `SV/pcie_sv_parameters.tcl:599`).
- Descriptor in memory, then doorbell: on x86 the store precedes the MMIO
  write in total store order, and the card reads only up to the tail it was
  given (INFERRED). Other architectures need a write barrier in the driver.
- Requests never cross 4 KiB (PCIE-SPEC 2.2.7).
- The engine never issues zero-length reads; inbound ones are covered by F1.
- Store-and-forward C2H packets.
- `readyLatency 3` on both streams (CONFIRMED `SV/pcie_sv_port.tcl:192,270`).

## 2. Microarchitecture of the 250 MHz edge

Design rule: the edge holds no policy. It has three TX sources, two RX sinks,
one 32 x 5-bit table and 32 armed bits. Scheduling, tag allocation, timeouts,
progress checks and 4 GiB decisions are in the 200 MHz engine; register
decode and completion formatting are in the 125 MHz domain.

Timing budget (INFERRED, to be confirmed by an unlocked multi-seed fit): each
stage has at most 3 LUT levels, or 2 levels plus one carry chain of at most
12 bits. No control signal drives more than about 64 loads without a
duplicate. HIP outputs go to a register with no logic; HIP inputs come from a
register with no logic.

### 2.1 Module boundaries

```
goblindma_edge                 top; contains every clock crossing of the DMA
  goblindma_edge_cfg           tl_cfg sampler (250)
  goblindma_edge_rx            RX parse, completion steering, request extraction (250)
  goblindma_edge_tagtab        armed bits and request_rows table (250)
  goblindma_edge_tx            packet former, arbiter, ready-latency control (250)
  goblindma_edge_cred          credit observation and optional gate (250)
  async_fifo x6           crossings (existing module, see F16)
  goblindma_reorder_ram        512 x 256 dual-clock RAM, write 250 / read 200
```

All crossings sit under `goblindma_edge` so one SDC wildcard scope covers them.

### 2.2 `goblindma_edge` ports

```systemverilog
module goblindma_edge #(
    parameter int TAGS = 32,          // tag = slot index, 16 rows of 32 B each
    parameter bit CPL_PAD_DW3 = 1'b1  // completion payload at DW4 (F6)
) (
    // ---- HIP, 250 MHz ----
    input  wire         clk250, input wire rst250_n,   // from HIP reset status
    input  wire [255:0] rx_st_data,
    input  wire         rx_st_sop, rx_st_eop, rx_st_valid, rx_st_err,
    input  wire [1:0]   rx_st_empty,
    input  wire [7:0]   rx_st_bar,
    output wire         rx_st_ready, rx_st_mask,
    output wire [255:0] tx_st_data,
    output wire         tx_st_sop, tx_st_eop, tx_st_valid, tx_st_err,
    output wire [1:0]   tx_st_empty,
    input  wire         tx_st_ready,
    input  wire [3:0]   tl_cfg_add, input wire [31:0] tl_cfg_ctl,
    input  wire [11:0]  tx_cred_datafcp, tx_cred_datafcnp, tx_cred_datafccp,
    input  wire [7:0]   tx_cred_hdrfcp, tx_cred_hdrfcnp, tx_cred_hdrfccp,
    input  wire [5:0]   tx_cred_fchipcons, tx_cred_fcinfinite,
    input  wire [7:0]   ko_cpl_spc_header, input wire [11:0] ko_cpl_spc_data,
    input  wire         rxfc_cplbuf_ovf,
    output wire         cpl_pending,
    output wire         app_msi_req, input wire app_msi_ack,
    output wire [4:0]   app_msi_num,

    // ---- engine, 200 MHz ----
    input  wire         clk200, input wire rst200_n,
    // read requests (MRd)
    input  wire         rd_valid, output wire rd_ready,
    input  wire [61:0]  rd_addr,      // address[63:2]
    input  wire         rd_is64,      // address[63:32] != 0
    input  wire [4:0]   rd_tag,
    input  wire [4:0]   rd_rows,      // 1..16 rows of 32 B
    // posted writes: payload rows first, then the header commits the packet
    input  wire         wd_valid, output wire wd_ready,
    input  wire [255:0] wd_row,
    input  wire         wh_valid, output wire wh_ready,
    input  wire [61:0]  wh_addr, input wire wh_is64,
    input  wire [4:0]   wh_rows,      // 1..8 rows; ignored when wh_half
    input  wire         wh_half,      // 16 B payload in wd_row[127:0] (CQ entry)
    input  wire         wh_msi,       // raise MSI after this packet's eop
    input  wire [4:0]   wh_msi_num,
    // completion events
    output wire         ev_valid, input wire ev_ready,
    output wire [4:0]   ev_tag,
    output wire [3:0]   ev_first_row,
    output wire [4:0]   ev_rows,      // 0 for a completion without data
    output wire         ev_last,
    output wire [2:0]   ev_error,     // 0 ok, 1 UR, 2 CA, 3 poisoned, 4 malformed
    // reorder RAM read port
    input  wire         rr_en, input wire [8:0] rr_addr,   // {tag, row}
    output wire [255:0] rr_data,      // 2 clocks after rr_en
    // tag quarantine
    input  wire         kill_valid, output wire kill_ready,
    input  wire [4:0]   kill_tag,
    // status, synchronised to 200 MHz
    output wire         edge_idle,
    output wire [2:0]   cfg_mps, cfg_mrrs, output wire cfg_bme,
    output wire [7:0]   cpl_spc_header, output wire [11:0] cpl_spc_data,

    // ---- control, 125 MHz ----
    input  wire         clk125, input wire rst125_n,
    output wire         rq_valid, input wire rq_ready,
    output wire         rq_bar2,      // 0: BAR0, 1: BAR2
    output wire         rq_write,
    output wire [11:0]  rq_addr,      // byte offset in the BAR, bits [1:0] = 0
    output wire [4:0]   rq_len,       // DW, 1..16; 0 means over-length read
    output wire [3:0]   rq_first_be, rq_last_be,
    output wire [31:0]  rq_wdata,
    output wire [28:0]  rq_ctx,       // {requester ID, tag, TC, attr[1:0]}
    input  wire         cp_valid, output wire cp_ready,
    input  wire [255:0] cp_beat,      // fully formed TX beat
    input  wire         cp_sop, cp_eop, input wire [1:0] cp_empty,
    output wire [12:0]  cfg_busdev_125,
    output wire [63:0]  edge_counters // drops, malformed, late completions
);
```

### 2.3 RX pipeline (`goblindma_edge_rx`)

Feed-forward, no stall. Each stage is a full register rank.

| Stage | Registers | Logic into the stage | Depth |
| --- | --- | --- | --- |
| R0 | `rx_st_*` as delivered | none | 0 |
| R1 | data; `is_cpl`, `is_cpld`, `is_mrd`, `is_mwr`, `is_4dw`; tag, status, EP, length, Byte Count, Lower Address; `bar2`; table read address | fmt/type decode of DW0[31:24]; field selection is wiring | 2 |
| R2 | data; `request_rows` (table output); `armed` (32:1 select by tag); header fields | 32 x 5 MLAB read; 32:1 mux | 3 |
| R3 | data; `accept`; `first_row`; `rows`; `last`; `error` | `first_row = request_rows - ByteCount[9:5]` (5-bit); `first_row + rows <= 16` (5-bit); alignment bits zero; status | 2 + carry |
| R4 | `wr_en`, `wr_addr[8:0]`, `wr_data[255:0]`; `half[127:0]`; event record; request record | row counter increment (4-bit); row assembly is wiring | 1 |

How the 256-bit path avoids wide muxes:

- Payload starts at DW4, so a 32 B row straddles two beats. The row is
  `{beat[127:0], half}` where `half` holds `[255:128]` of the previous beat of
  the same packet. This is wiring plus one 128-bit register with enable. There
  is no shifter and no multiplexer on the data.
- On the sop beat: no write, `half <= beat[255:128]`. On every later valid
  beat: write one row, then update `half`. Gaps in `rx_st_valid` only pause
  the enable.
- The only data-dependent selection is `accept`, which gates `wr_en` (one
  bit), not the data.
- The stages are feed-forward, so one more rank can be inserted between R4 and
  the RAM if placement needs it. Mark the ranks so Quartus does not merge them
  into a RAM-based shift register.

Completion steering:

- `wr_addr = {tag, first_row + beat_index}`.
- At the header: push one event `{tag, first_row, rows, last, error}`.
  `last` is `ByteCount == 4 x length`, or any non-successful status.
- A final or failed completion disarms the tag at R4. A completion for a
  disarmed tag is dropped and counted (late completion, F4).
- A completion without data is one beat. Up to 32 can arrive back to back, so
  the event FIFO is 64 deep and its overflow is a sticky fatal flag.

Requests (BAR0 and BAR2):

- Record: `{bar2, write, addr[11:2], length, first_be, last_be, wdata,
  requester ID, tag, TC, attr}`, about 100 bits, pushed at R4.
- Write data for a 1-DW write is DW3, DW4 or DW5 depending on `is_4dw` and
  address bit 2: a 3:1 mux on 32 bits, one LUT level, selected by bits
  registered at R1.
- `rx_st_ready` is 1 except when the request FIFO has fewer than 8 free
  entries. `rx_st_mask` rises at 4 used entries to hold back further reads.
  The FIFO is 32 deep; with `readyLatency 3` and four pipeline ranks, 8 free
  entries is the margin (INFERRED; the number of requests that may still
  arrive after `rx_st_mask` is UNVERIFIED, which is why ready is the backstop).
- Because ready can drop, F3's cap is required, not optional.

### 2.4 Tag table (`goblindma_edge_tagtab`)

- `request_rows`: 32 x 5 MLAB. Written by TX when the MRd is granted. Read by
  RX at R1/R2. Write and read of one entry are microseconds apart.
- `armed[31:0]`: flip-flops. Set by TX grant; cleared by RX final completion,
  by `kill`, and by edge reset. Set and clear of one tag cannot coincide
  because the engine reissues a tag only after it saw the `last` event.
- `cpl_pending = |armed`.

```systemverilog
module goblindma_edge_tagtab (
    input  wire clk, input wire rst_n,
    input  wire issue_valid, input wire [4:0] issue_tag, issue_rows,
    input  wire [4:0] lookup_tag,           // registered inside (R1)
    output wire [4:0] lookup_rows, output wire lookup_armed,   // valid at R2
    input  wire done_valid, input wire [4:0] done_tag,
    input  wire kill_valid, input wire [4:0] kill_tag,
    output wire any_armed
);
```

### 2.5 TX pipeline (`goblindma_edge_tx`, `goblindma_edge_cred`)

Sources: `cp` (completion beats from 125 MHz), `wr` (posted stream: header
FIFO plus row FIFO), `rd` (read requests).

| Stage | Registers | Logic into the stage | Depth |
| --- | --- | --- | --- |
| T0 | FIFO heads: `cp` beat, `rd` record, `wh` record, `wd` row | none (FIFO output registers) | 0 |
| T1 | `hdr_rd[127:0]`, `hdr_wr[127:0]`, beat counts, `rows`, per-class `ok` bits | DW2/DW3 selected by `is64` (2:1); constant fields; requester ID insert | 1 |
| T2 | one-hot `grant`; FSM state; beat counter; `tag issue` strobe | priority/round-robin over 3 valids, 3 ok bits, `bme`, `busy` | 2 |
| T3 | `tx_st_data`, `sop`, `eop`, `empty`, `valid`; `hold[127:0]` | low half: `hdr_rd` / `hdr_wr` / `hold` / `cp_beat` (4:1); high half: `wd_row[127:0]` / `cp_beat` (2:1) with synchronous clear | 2 / 1 |

Data path:

- Posted write of `k` rows: beat 0 is `{row0[127:0], header}`; beat `i` is
  `{row_i[127:0], row_(i-1)[255:128]}`; the last beat is
  `{zeros, row_(k-1)[255:128]}`. `hold` keeps `row[255:128]`. Again a fixed
  128-bit offset and no shifter. A CQ entry (`wh_half`) is the single beat
  `{row[127:0], header}`.
- Header DW3 is the pad (3DW) or the low address (4DW); that choice is made at
  T1 from `is64`.
- The 4:1 mux on the low half is two LUT levels in the worst case. To keep it
  at one, merge `hdr_rd` and `hdr_wr` at T1 into a single `hdr_req` selected
  by the T2 grant of the previous cycle (the two request headers differ only
  in fmt/type, length and tag). Then the low half is 3:1 and fits one 6-input
  LUT per bit.

Ready latency:

- `ready_r1`, `ready_r2` are plain registers of `tx_st_ready`; `adv = ready_r2`
  is the clock enable of T3, the FSM, the beat counter and the row FIFO pop.
  A beat registered at T3 while `adv` is 1 appears exactly three cycles after
  the ready it answers. Duplicate `ready_r2` per about 64 loads.
- A packet is granted only when its payload is fully in the row FIFO (the
  header record is pushed last by the engine), so the former never waits for
  data inside a packet.

Arbiter: completions first; then round-robin between `wr` and `rd`. `bme = 0`
masks `wr` and `rd` at packet boundaries. On an `rd` grant the edge writes
`request_rows` and sets `armed`. On the eop of a `wr` packet with `wh_msi`,
`app_msi_req` is raised until `app_msi_ack`.

Credit block (`goblindma_edge_cred`), in two steps (F5):

1. v1: no gate. Sample the `tx_cred_*` buses into a snapshot readable through
   the control registers, with min/max trackers. `ok` bits are constant 1.
2. If the card shows limit semantics: per class, `consumed` counts what the
   edge granted plus `tx_cred_fchipcons` pulses. Stage A registers
   `avail = limit - consumed` (8 or 12 bits, modulo). Stage B registers
   `ok = avail >= need`, with `need` a constant per class (posted data:
   MPS / 16). After every grant of a class its `ok` is forced low for two
   cycles to cover the two-stage staleness. A stale limit is always too small,
   so lag in the HIP's update can only delay a grant, never overrun.
3. If the card shows available-credit semantics, use Intel's
   grant-batch-then-wait scheme with the lag measured on the card.

```systemverilog
module goblindma_edge_tx (
    input  wire clk, input wire rst_n,
    output reg  [255:0] tx_st_data, output reg tx_st_sop, tx_st_eop, tx_st_valid,
    output reg  [1:0] tx_st_empty, input wire tx_st_ready,
    input  wire cp_valid, output wire cp_pop,
    input  wire [255:0] cp_beat, input wire cp_sop, cp_eop, input wire [1:0] cp_empty,
    input  wire rd_valid, output wire rd_pop,
    input  wire [61:0] rd_addr, input wire rd_is64, input wire [4:0] rd_tag, rd_rows,
    input  wire wh_valid, output wire wh_pop,
    input  wire [61:0] wh_addr, input wire wh_is64, wh_half, wh_msi,
    input  wire [4:0] wh_rows, wh_msi_num,
    input  wire wd_valid, output wire wd_pop, input wire [255:0] wd_row,
    input  wire [15:0] requester_id, input wire bme,
    input  wire ok_posted, ok_nonposted, ok_completion,
    output wire granted_posted, granted_nonposted, granted_completion,
    output wire [5:0] granted_rows,
    output wire issue_valid, output wire [4:0] issue_tag, issue_rows,
    output reg  app_msi_req, input wire app_msi_ack, output reg [4:0] app_msi_num,
    output wire idle
);
```

### 2.6 What the other domains do for the edge

- 125 MHz: executes register and BAR0 accesses; builds the completion as one
  to three complete 256-bit beats, including completer ID, Byte Count, Lower
  Address and the pad for `addr[2] = 0` versus data at DW3 for `addr[2] = 1`.
  The variable alignment is therefore solved at 125 MHz.
- 200 MHz: everything else, including the F3 admission count, the F7 progress
  check, the timeout timers and the F4 quarantine decision.

### 2.7 Memories and crossings

M20K (VENDOR-DOC from memory of the Stratix V handbook unless stated): simple
dual-port mode supports 512 x 40 with independent read and write clocks; true
dual-port mode is limited to 20 bits per port, so it is the wrong mode here.
With independent clocks, a read during a write to the same address returns
undefined data. Use the M20K output register plus one fabric register on the
read side. The handbook limits should be re-read before RTL; they are not in
the local corpus.

| Structure | Write / read | Size | Blocks |
| --- | --- | --- | --- |
| Reorder RAM | 250 / 200 | 512 x 256, simple dual-port, `no_rw_check`, output registered | 7 M20K |
| Posted row FIFO | 200 / 250 | 512 x 256 `async_fifo` | 7 M20K |
| Posted header FIFO | 200 / 250 | 32 x 76 | MLAB |
| Read request FIFO | 200 / 250 | 16 x 73 | MLAB |
| Completion event FIFO | 250 / 200 | 64 x 18 | MLAB |
| Tag kill FIFO | 200 / 250 | 4 x 5 | MLAB |
| Host request FIFO | 250 / 125 | 32 x ~100 | MLAB |
| Completion beat FIFO | 125 / 250 | 8 x 260 | MLAB |

Total 14 M20K of the 24 budgeted.

Rules that make the reorder RAM safe without a data-path constraint:

- The engine reads a row only after it popped the event that covers it. The
  event is pushed in the cycle its first row is written and the rest follow
  at one row per beat, so the engine must wait `rows` 250 MHz periods after
  the event, or simpler, read a tag only after its `last` event plus two
  200 MHz clocks. The Gray-pointer synchroniser already adds two.
- There is no fabric path between the two ports, so the RAM itself needs no
  exception.

SDC, scoped per the repository convention (exempt named synchroniser entries,
no clock-group cuts). Register names are those in `async_fifo.sv`
(CONFIRMED lines 52-53, 63, 99). The `set_net_delay` and `set_max_skew`
option names are from Intel's DCFIFO constraints (VENDOR-DOC from memory) and
must be checked against Quartus 25.1 Standard in the first fit.

```tcl
# Gray pointers, both directions, every async_fifo under goblindma_edge.
foreach {src dst clk} {
    wptr_gray    wptr_gray_r1  rd
    rptr_gray    rptr_gray_w1  wr
} {
    set from [get_registers "*|goblindma_edge:*|async_fifo:*|${src}[*]"]
    set to   [get_registers "*|goblindma_edge:*|async_fifo:*|${dst}[*]"]
    set_false_path -from $from -to $to
    set_net_delay -from $from -to $to -max \
        -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
    set_max_skew  -from $from -to $to \
        -get_skew_value_from_clock_period src_clock_period -skew_value_multiplier 0.8
}
# Asynchronous reset assertion into each side's two-flop release chain.
set_false_path -to [get_registers {*|goblindma_edge:*|async_fifo:*|wr_rst1 \
    *|goblindma_edge:*|async_fifo:*|wr_rst2 *|goblindma_edge:*|async_fifo:*|rd_rst1 \
    *|goblindma_edge:*|async_fifo:*|rd_rst2}]
```

- MLAB FIFOs: the MLAB is written on the write clock and read
  combinationally into `ram_q` on the read clock. That is a real cross-clock
  path from the memory cells to `ram_q`. It is safe by protocol (the entry is
  stable two read clocks before the pointer shows it) and needs
  `set_false_path` plus a `set_net_delay` of one read period from the MLAB
  cells to `ram_q[*]`. The inferred cell names must be taken from a first
  synthesis. If that proves awkward, use M20K for these FIFOs instead (about
  9 more blocks, which reaches the 24-block budget).
- Quasi-static configuration (`cfg_mps`, `cfg_mrrs`, `cfg_busdev`,
  `ko_cpl_spc_*`): the existing word-mirror crossing with its existing
  constraint pattern. `cfg_bme` is used directly at 250 MHz in the TX arbiter
  and mirrored to the engine.
- `edge_idle` and the counters: two-flop synchronisers with `set_false_path`
  to the first flop only.
- `clk250` to `clk200` and `clk125` must not be put in an asynchronous clock
  group: that would hide a missing synchroniser.

### 2.8 `goblindma_edge_rx` and `goblindma_edge_cfg` ports

```systemverilog
module goblindma_edge_rx #(parameter bit CPL_PAD_DW3 = 1'b1) (
    input  wire clk, input wire rst_n,
    input  wire [255:0] rx_st_data, input wire rx_st_sop, rx_st_eop, rx_st_valid,
    input  wire rx_st_err, input wire [7:0] rx_st_bar,
    output reg  rx_st_ready, rx_st_mask,
    output wire [4:0] lookup_tag, input wire [4:0] lookup_rows, input wire lookup_armed,
    output reg  done_valid, output reg [4:0] done_tag,
    output reg  ram_we, output reg [8:0] ram_addr, output reg [255:0] ram_data,
    output reg  ev_push, output reg [17:0] ev_record, input wire ev_full,
    output reg  rq_push, output reg [99:0] rq_record, input wire [5:0] rq_free,
    output reg  [5:0] count_strobes   // late, malformed, dropped write, unknown type, poisoned, overflow
);

module goblindma_edge_cfg (
    input  wire clk, input wire rst_n,
    input  wire [3:0] tl_cfg_add, input wire [31:0] tl_cfg_ctl,
    output reg  [12:0] busdev,        // index 0xF [12:0]
    output reg  [2:0] mps, mrrs,      // index 0 [23:21], [30:28]
    output reg  bme,                  // index 3 [10]
    output reg  msi_enable            // index 0xD [0]
);
```

Field positions: RIFFA `altera.vh:46-60` (CONFIRMED read; community) and
`CD/altpcierd_tl_cfg_sample.v:134-147` (CONFIRMED). Sample `tl_cfg_ctl` only
when `tl_cfg_add` has been stable for two cycles (INFERRED safe rule; the
vendor sampler uses an address-change detector).

## 3. The three decisions most likely to bite

1. **Fixed DW4 completion payload with Byte Count addressing (F6, F7).**
   Simulation shares the assumption, so it needs two parts.
   - Test: a root-port model returns each read as random RCB-multiple splits
     (64 and 128 B), limited by MPS 128/256/512, interleaved across tags,
     with back-to-back packets, `rx_st_valid` gaps, one-beat UR completions
     and 32 B descriptor completions. The same beats also drive
     `pcie_sv_if_rx` as the reference model; the reorder RAM must match it DW
     for DW, and the event stream must match the model's splits.
   - Negative cases: Lower Address bit 2 set, length not a multiple of 8 DW,
     wrong Byte Count, unarmed tag. Each must leave the RAM untouched and
     raise the error.
   - On card: a known-pattern H2C read as the first DMA test, since only that
     proves the HIP's pad rule for completions.

2. **Inbound requests of any shape (F1, F2).** This has already frozen the
   host once.
   - Test: random MRd and MWr on BAR0 and BAR2 with length 1 to 1024 DW, every
     First/Last BE combination, 3DW and 4DW headers, both `addr[2]` values,
     bursts faster than the 125 MHz side drains, plus messages and unknown
     types. Assertions: `rx_st_ready` never stays low longer than a bound;
     every read gets exactly one completion with correct requester ID, tag,
     Byte Count, Lower Address and length; no completion for writes; DMA
     completions keep flowing during the burst.

3. **Tag lifecycle against the HIP completion buffer (F3, F4, F11).**
   - Test: the model withholds some completions past the timeout, the host
     resets the channel and resubmits, then the model delivers the late
     completions. Scoreboard: no RAM write for a disarmed tag, quarantined
     tags never reissued, `idle` only when the model holds nothing for the
     edge and every edge FIFO is empty.
   - A model of the HIP buffer with `ko_cpl_spc_*` limits and random
     `rx_st_ready` stalls asserts that outstanding CplH and CplD never exceed
     the limits. Repeat with BME toggling and with link-down in mid-transfer.

Also worth one directed test, though outside the top three: a TX monitor that
enforces `readyLatency 3` under random `tx_st_ready`, decodes every packet for
the pad rule, the 4 GiB header rule and the 4 KiB rule, and checks that each
CQ write follows the last data packet of its descriptor (F8).

## 4. Open items this review could not settle offline

- `tx_cred_*` semantics and whether the HIP gates on credits itself (F5).
- The HIP's pad rule for received completions (F6).
- Behaviour of HIP tag checking on timeout and tag reuse (F4).
- `tx_st_empty` encoding for a half-used last beat (F15).
- How many requests can arrive after `rx_st_mask` rises (section 2.3).
- What our host's root complex does on a Completer Abort (F1).
- M20K mixed-clock limits from the handbook, and the `set_net_delay` /
  `set_max_skew` option spelling in Quartus 25.1 Standard (section 2.7).
- Whether `async_fifo.sv` meets 250 MHz at 256 bits wide (F16): a small
  out-of-context fit answers it and is mechanical work.

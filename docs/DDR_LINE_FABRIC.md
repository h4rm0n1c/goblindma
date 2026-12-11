# DDR line fabric

The DDR line fabric is the Gen3 DMA path between the PCIe data movers and
the DDR3 EMIF. It replaces the single-outstanding path, which used a toggle
mailbox and a guarded client port. It is built with
`CATAPULT_PCIE_GEN=3 CATAPULT_DDR_DMA_TARGET=1`, which sets
`CATAPULT_GEN3_DMA`, `CATAPULT_PAGE_ADMISSION` and
`CATAPULT_DDR_LINE_FABRIC`.

Status (2026-11-12):

- **Unit and integration simulation CONFIRMED.** Results are in the
  Verification section.
- **Quartus build: in progress.**
- **Card measurement: none yet.** The last card measurement is the
  single-line image 8add452c, at (card figure omitted) for 4 KiB.

## Topology

```
PCIe domain (250 MHz)                              AFI domain (200 MHz)   
dma_rd_master --256b burst--> data_write ┐
                                         ├ ddr_line_burst_port ─┐
dma_wr_master <-256b burst--- data_read  ┘   (in the DMA gate)  │
                                                                 │ 64-byte lines
ddr_aperture_port (table + validator) --lease(ok, generation)--> ddr_line_cdc
   ↑ entries validated through ddr_page_admission_lookup
                                                    async FIFOs ─┼─> ddr_line_fast_path ─> command stage ─> EMIF
                                                                 │        ↑ svc_* (priority)
                                                        ddr_multi_client_memory_service
                                                         (allocation, ownership, bad pages,
                                                          admission generation, retirement)
```

| Module | File | Domain |
|---|---|---|
| `ddr_line_burst_port` | `hardware/platform/rtl/ddr_line_burst_port.sv` | PCIe |
| `ddr_line_cdc` (two `async_fifo`s plus Gray counters) | `hardware/platform/rtl/ddr_line_cdc.sv` | both |
| `ddr_line_fast_path` | `hardware/ddr3_bringup/rtl/ddr_line_fast_path.sv` | AFI |
| `ddr_emif_command_stage` (inside the fast path) | `hardware/ddr3_bringup/rtl/ddr_emif_command_stage.sv` | AFI |
| `sync_fifo`, `async_fifo` | `hardware/platform/rtl/` | — |

Qsys gives each data mover its own point-to-point interconnect: `mm_interconnect_2`
connects `dma_rd_master` to `data_write`, and `mm_interconnect_4` connects
`dma_wr_master` to `data_read`. Neither has a width or burst adapter.
`scripts/generate-native-gen3-ddr-subsystem.sh` fails if an adapter appears.

## Contracts

**Lines.** Every request is one aligned 64-byte DDR line, which is one EMIF
beat (BL8, 512 bits).

- The burst port pairs 32-byte beats into lines.
- A lone half-line is sent with the other half's byte enables clear.
- `address[5:0]` is ignored.

**Writes are posted.**

- The fast path counts each finished or rejected write.
- `ddr_line_cdc` returns two 16-bit counters as Gray code: completions and
  failures, plus the code of a recent failure.
- The burst port's `busy` output stays high until completions equal issued
  writes. The operation gate's drain therefore waits for every write.

**Reads use credits.**

- The burst port keeps at most `RESPONSE_CREDITS` (256) line reads
  outstanding. The response FIFO holds 512 entries.
- The AFI side never waits for response space.
- Responses return in request order, one per read.
- A rejected read returns zero data with an error code, after any older reads.

**EMIF arbitration.**

- The guarded memory-service port has priority.
- A command the fast path presents while waitrequest is high is held unchanged
  until it is accepted (Avalon hold rule). There is no combinational path from
  waitrequest back to read or write.
- **Registered command stage** (`ddr_emif_command_stage`, a two-entry queue) sits
  between the fast path's mux and the EMIF user port:
  - the EMIF sees read, write, address, data and byte enables straight from
    registers, through a 2:1 select on a registered pointer;
  - the fast path and the guarded service see a registered waitrequest (stage
    full);
  - the EMIF's combinational waitrequest reaches only the stage's occupancy and
    pointer flops. The entry registers load whenever the stage is not full, so
    their 600-bit enable depends on neither upstream valid nor EMIF waitrequest.
- Why: the UniPHY controller's waitrequest is combinational and its command
  inputs feed more controller logic. Builds `dJwMgh`..`FruxFy` met `afi_clk`
  by only 0.025–0.166 ns, each limited by a different one of our control
  signals on the command or waitrequest path. The stage cuts all of them at once.
- Behaviour:
  - one command per clock while the EMIF accepts (occupancy stays at one);
  - one command is absorbed when the EMIF stalls;
  - order is kept, so a command accepted by the stage is committed in order,
    as one accepted by the EMIF was before;
  - write completion is reported at stage acceptance, and every DDR reader
    goes through the same stage, so reads after writes still see the data;
  - cost: one AFI clock per command. Measured throughput is unchanged (unit
    4 KiB: 159/186 PCIe cycles before and after).
- The service's single outstanding read is routed back by a source tracker.
- The tracker's room flag is a register (count below its limit minus two), so
  the fast-path command does not depend on a FIFO count compare. Before, that
  compare fed the EMIF controller's combinational waitrequest and set the
  worst path (build `IOBGSs`, +0.128 ns). A simulation check fails on tracker
  overflow.

## Authority

The memory service stays the only authority over pages. The fast path only
checks a lease that the service issued.

1. **PCIe side.** `ddr_page_admission_lookup` asks the service whether the
   selected window page belongs to the DMA client (client 1), is allocated,
   and is healthy in the bad-page map. The answer is tagged with the service's
   *admission generation*.
2. **Generation changes.** The service increments the generation only on
   revocation:
   - retirement-barrier start;
   - retire done;
   - any `map_ready` change.

   Allocation does not move it. Pages are never freed and the frontier only
   advances, so allocation can only grant ownership; it cannot revoke any.
   A "not owned" answer that a later allocation makes stale is re-queried by
   the lookup every `NEGATIVE_RETRY_CYCLES` PCIe clocks (256 by default,
   about 1 µs) while the same page stays selected.
3. **Tagging.** The burst port takes each line's page from the aperture table
   (`ddr_aperture_port`, [MULTI_PAGE_DMA.md](https://github.com/h4rm0n1c/x930613-board-reference/blob/main/docs/MULTI_PAGE_DMA.md) Phase A) and
   poisons locally (code 6) any line whose entry the validator did not find
   owned, or (code 8) beyond the armed count. `ddr_line_cdc` sets `lease_ok`
   while the table is armed and its generation is current; the table's armed
   generation travels with the line. The legacy BAR0 window programs slot 0.
4. **AFI side.** `ddr_line_fast_path` accepts a line only if all of these hold:
   - `lease_ok` is set;
   - the lease generation equals the *current* generation;
   - the service is qualified and its map is ready;
   - no retirement barrier is active;
   - the page is inside the device and below the allocation frontier.

   Any later revocation changes the generation, so later lines with the old
   lease are rejected.
5. **Retirement.**
   - The barrier's drain condition includes the fast path's `drained`: no fast
     read is outstanding at the EMIF, no command is held, and the command stage
     is empty.
   - While the barrier is active, nothing new issues.
6. **Fatal ECC on a fast read.**
   - The data is zeroed and the error is `f`.
   - A runtime fault for that page joins the service's fault stream into
     `ddr_runtime_fault_manager`, which retires the page.
   - While a fast-path fault is pending, the fast path issues nothing and the
     service holds its guarded requests (`external_hold`).

## Error codes (DMA completion `ddr_error_code`)

| Code | Source | Meaning |
|---|---|---|
| 2 | fast path | page outside the device |
| 3 | fast path | service not ready, map not ready, or barrier active (retry) |
| 4 | fast path | page not allocated (above the frontier) |
| 6 | fast path | no current lease (foreign page, or stale generation) |
| 7 | burst port | protocol (orphan half-line) |
| 8 | burst port | window invalid or out of range when the line formed |
| e | CDC | write failure whose code changed while it was being sampled |
| f | fast path / burst port | fatal ECC read; or the DDR path faulted |

## Throughput

**Theoretical ceiling.** The ceiling is set by PCIe, not by DDR:

- PCIe is 256 bits at 250 MHz, or (card figure omitted) per direction.
- The EMIF is 512 bits at 200 MHz (DDR3-1600, the DRAM speed-grade maximum), or 12.8 GB/s, shared by
  both directions and by refresh.
- A Gen3 x8 link carries about 7.9 GB/s raw per direction, before TLP
  overhead.

**Simulation results for 4 KiB, including drain:**

| Testbench | Write | Read |
|---|---|---|
| Unit (EMIF latency 6–30 AFI cycles, random waitrequest) | 157 PCIe cycles (6.5 GB/s) | 183 PCIe cycles (5.6 GB/s) |
| Real memory service, with client-0 traffic alongside | 130–139 PCIe cycles | 152–161 PCIe cycles |

**What still limits throughput on the card.** One DMA descriptor moves one
4 KiB page through a window that is set by MMIO. The per-transfer fixed cost
of about 7 µs (descriptor, window selection and completion mailbox) dominates
at 4 KiB. The next step is a multi-page window, or a page list per descriptor,
so that one descriptor covers many pages. The line fabric already sustains
many lines in flight, and it does not need to change for that step.

**Allocation during a DMA (fixed 2026-11-13).** Allocation used to
increment the admission generation, so a DMA running while the host allocated
another page failed with code 6. Allocation no longer moves the generation
(see Authority), so host software may allocate while DMAs are in flight.
`ddr_line_fabric_service_tb` streams 128 line reads while two pages are
allocated and checks for no errors and an unchanged lease.

## Reuse

To add a new streaming client, give it a line source in its own clock domain
and attach it as follows:

- **Clock crossing:** instantiate another `ddr_line_cdc` for it.
- **Merging sources:** put an arbiter on the CDC destination side, in front of
  `ddr_line_fast_path`.
- **Read ordering:** keep a per-source tag in the read tracker
  (`read_sources`) so each response returns to its own source.
- **Authority:** the client needs a lease from the service, through an
  admission lookup for its own page selection.

`ddr_line_burst_port` is specific to the Intel 256-bit AVMM data movers. The
CDC and the fast path depend only on the line contract above.

## Timing constraints

`scripts/build-catapult-diag.sh` (Gen3 DMA) constrains the crossing as
follows:

- **Gray buses.** This covers both FIFOs' `wptr_gray` and `rptr_gray`, plus
  `complete_gray` and `error_gray`. Each bus gets, as in Intel's dcfifo
  constraints:
  - `set_net_delay -max 2.000`;
  - `set_max_skew 2.000`, which is half the 4-ns PCIe period.
- **Clock-relative analysis.** The same paths are relaxed with
  `set_max_delay 100` / `set_min_delay -100`. A `set_false_path` would make
  Quartus ignore the skew constraint (warning 332182, seen in the second fit).
- **Why not a tight `set_max_delay`.** The first fit used
  `set_max_delay 3.000`, but TimeQuest adds the clock-tree latencies of the two
  unrelated clocks. That fit failed by −0.92 ns on paths with about 0.5 ns of
  data delay.
- **Other cuts.**
  - The quasi-static error code is cut.
  - Reset release flops are cut from the reset sources.
- **Missing crossings.** The script errors if any listed crossing is missing
  from the netlist.
- **Post-fit check.** Net-delay and skew results do not appear in the
  setup/hold summary. `scripts/check-line-fabric-cdc.tcl` runs after the fit
  and fails the build unless every corner reports all six net-delay
  constraints and the skew paths with non-negative slack.
  - `report_net_delay` returns nothing, so the script parses its table.
  - The check fails closed when the constraints are absent.
  - On the second fit's placement it measured net delay ≥ +1.01 ns and skew
    ≥ +0.92 ns at all corners.

Registered timing boundaries in the RTL (from the first fit's review):

| Boundary | Where | Why it is safe |
|---|---|---|
| `table_valid` registered; table entry read one stage ahead | burst port | Table writes and arming are refused while the port is busy, and the AFI side rechecks the generation. |
| `busy` registered | burst port | The Avalon strobes stay ORed in directly, so coverage is continuous. |
| Lease bundle (ok, generation) registered | CDC | Per-line pages come from the validated table; the AFI side checks the generation. |

## Verification

All of these are host-only.

**`scripts/sim-ddr-line-fabric.sh`** (Icarus and Verilator):

- `ddr_line_fabric_tb` (burst port, CDC and fast path against an EMIF model):
  - random bursts of 1–16 beats with any start beat and random byte enables;
  - pipelined reads;
  - concurrent guarded-service traffic;
  - window loss, lease change, barrier, and fatal ECC;
  - assertions that neither the EMIF command nor the command-stage input
    changes under its waitrequest.
- `ddr_line_fabric_service_tb` (CDC and fast path with the real admission
  lookup, memory service and fault manager):
  - an owned page streams in and out byte-exact, alongside client-0 traffic;
  - allocations during a read stream leave the lease and generation intact;
  - foreign and unallocated pages are rejected with no EMIF access;
  - a retirement during a read stream waits for the fast path (the barrier
    waited 21 AFI cycles), and the fast path never reaches the retired page
    afterwards;
  - fatal ECC retires the page and withdraws its lease, while other pages
    keep working.

**Other checks:**

- `scripts/sim-dma-operation-gate.sh`: the DMA gate with the burst port. It
  covers posted writes, completion by counter, and ownership loss during a
  read.
- `scripts/sim-ddr-page-admission.sh`: the lookup's lease outputs agree with
  `page_owned_ok`; allocation keeps the generation and a held lease; a stale
  negative recovers after the retry back-off (263 PCIe cycles in the test).
- `scripts/sim-gen3-dma-roundtrip.sh` and `scripts/sim-gen3-dma-host-tool.sh`
  (with `GEN3_DMA_SYNTHESIS=...`): the generated Qsys fabric and real data
  movers against a pipelined line-conduit model, byte-exact.

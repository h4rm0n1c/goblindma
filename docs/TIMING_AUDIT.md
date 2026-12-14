# Timing audit — 2026-11-15

Every clock domain, every operating corner, of build `obpVMG` (the registered
EMIF command stage). It checks whether the thin margins of builds `dJwMgh`..`FruxFy`
came from one structural cause or point to wider problems in our design or in
the Intel IP. Evidence label: **CONFIRMED** from post-fit timing of our builds
(not hardware measurement).

Tools (database only, never program hardware):

- `scripts/timing-audit.tcl`: all corners. It writes every setup/recovery path
  under 1.0 ns, every hold/removal path under 0.5 ns, worst slack per clock,
  unconstrained paths and `check_timing`.
- `scripts/timing-audit-summary.py`: groups the paths by source and destination
  block, so a cluster reads as one line.

Run it as:

```
quartus_sta -t scripts/timing-audit.tcl build/<b>/project/catapult_diag <out>
python3 scripts/timing-audit-summary.py <out>
```

## Worst setup slack per clock

| Clock | IOBGSs | FruxFy | obpVMG | Limited by |
|---|---|---|---|---|
| DDR `pll_dq_write_clk` | +0.275 | +0.275 | +0.275 | Intel PHY: PLL counter to I/O (fixed) |
| DDR `afi_clk` (200 MHz, our DDR logic) | +0.128 | +0.025 | **+0.310** | our control-plane logic (below) |
| PCIe `coreclkout` (250 MHz) | +0.660 | +0.783 | +0.687 | hard IP → `goblindma_edge`, 1 level |
| `board_clk125` | | | +1.611 | |

There is no recovery path under 0.5 ns. Hold and removal minima are 0.04–0.10 ns in every domain.
That is normal: the fitter pads hold paths only to just above zero.

## Findings

1. **The EMIF boundary is closed.** After the command stage, nothing of ours
   reaches the controller under 0.5 ns. The nearest paths are:
   - the startup qualifier's EMIF select mux (`bist_done` → controller,
     3 levels, +0.513);
   - the read return into the lease adapter's response RAM (controller →
     `goblindma_ddr|responses`, 4 levels, +0.499).
2. **PCIe is healthy.** The whole 250 MHz domain has two paths under 1.0 ns, both
   from the hard IP into `goblindma_edge` through one level of logic (+0.687).
   GoblinDMA's own paths are all above 1.0 ns.
3. **The Intel PHY path is fixed.** `pll_dq_write_clk` is +0.275 ns in every build: a
   PLL output counter to the I/O registers. It doesn't depend on our logic or
   placement, and Intel's timing model signs it off.
4. **What limits `afi_clk` now** is our own control-plane logic: 4–6 logic levels
   in rarely used paths. Each is the pattern behind the earlier failures, a
   compare deciding in the same cycle whether a register loads.

   | Slack | Path | Cause |
   |---|---|---|
   | +0.310 | startup BIST `current_phase`/`word_index` → `qualification_fault_word_address` | the capture enable is a 512-bit `readdata != expected` compare plus an error OR |
   | +0.333 | allocator `allocated_page_limit` → guard `response_readdata` (512 bits) | the guard clears `response_readdata` in five error branches, so the register's enable includes the page-limit compare |
   | +0.373 | `page_owner` RAM read → `admission_response_generation_gray` | the unregistered RAM output, compared with the client and page limit, gates the response registers |
   | +0.420 | `bad_map` → `page_owner` read enable | |

   Fixed (2026-11-15), each by taking the compare out of the load decision:
   - **Guard:** `response_readdata` has its own load enable. It is cleared every
     cycle in IDLE and loaded only with read data in READ_WAIT. The six
     per-branch clears are gone. The data is read only with `response_valid`,
     and every error response still carries zero data.
   - **BIST:** the expected pattern is a register. Phase and address are stable
     from the start of a read until its data returns, and data cannot arrive in
     the cycle the read is accepted. A simulation check fails if data ever
     arrives with a stale pattern; it held across the BIST and DDR suites.
   - **Admission:** state 1 registers the accept/reject decision and a new state
     4 acts on it. That costs one AFI cycle per page admission.
   - `bad_map` → owner read enable (+0.420) is left as it is.
5. **`check_timing` findings are all inside Intel IP.**
   - No clock: 6,373 in the PCIe transceiver PHY's hard PCS, 181 in the DDR PHY
     I/O and read path.
   - Multiple clocks: 3,168 in the DDR PHY, 211 in the transceiver PHY.
   - Partial multicycle: all in the DDR PHY.
   - None is in our logic.
6. **Unconstrained ports.** Only the JTAG pins (`altera_reserved_*`), `led0` and
   `pcie1_perst_n` (partially constrained; asynchronous reset input) are unconstrained.
   There are two illegal clocks: transceiver channel 4 `clocktopld` and
   `observablebyteserdesclock`, inside the Intel PHY, unused by our logic.

## Conclusion

The thin margins had one structural cause, now removed: our logic
was wired straight to the EMIF's combinational interface. The audit shows no
second hidden problem at the PCIe boundary or inside the Intel IP. What remains
is ordinary logic depth in three of our own control-plane blocks, each about
0.3 ns from failing.

## A reset crossing found by the trim build

- The trimmed build `uNJ9VT` (RTL identical to `obpVMG`) failed removal on
  `coreclkout` at −0.070 ns (TNS −0.210, three paths).
- The path runs from Intel's PCIe Qsys reset controller, released on
  `board_clk125`, into the asynchronous clear of `altpcie_reconfig_driver`'s own
  three-flop reset synchronizer, `reset_sync_pldclk_r`, on `coreclkout`.
- A removal check between two unrelated clocks into a synchronizer is
  meaningless. Nothing constrained the crossing, so placement alone decided
  pass or fail: `obpVMG` passed by chance.
- `pcie1_inventory.sdc` now cuts only that clear, in the same way as the existing
  HIP reset synchronizer exceptions. If the pattern ever matches nothing, it
  raises a critical warning.
- Re-timed on the `uNJ9VT` database with the constraint added, every corner passes
  (worst removal +0.080 ns).

## DDR calibration-debug master removed

- `USER_DEBUG_LEVEL=1` in the reference EMIF adds `dmaster`, a JTAG Avalon
  master on the sequencer debug port and the PHY soft-reset request. It is used
  only by Intel's EMIF debug toolkit, and none of our tools use it.
- `build-catapult-diag.sh` now generates the DDR IP with `DDR_SEQ_DEBUG=0`. The
  standalone calibration and BIST images keep it.
- In the trimmed generation, `dmaster` has no remaining references, the soft-reset
  request is tied off, and the Qsys warnings are identical to the untrimmed run.
- The CSR master `if_csr_m0` stays. `read_ddr_ecc_csr.tcl` and
  `capture_ddr_ecc_sweep.tcl` reach the controller's ECC registers through it,
  and both now accept a one-master image. That layout is **UNVERIFIED** on hardware
  until the first read.

## Build i8Nxyr (stage + trim + three fixes + reset constraint): fails hold

Not loaded. Worst setup slack +0.158 ns, hold −0.016 ns.

- **Hold, `altera_reserved_tck`, −0.016 ns** inside Intel's CSR JTAG master
  `if_csr_m0` (JTAG streaming counters).
  - TCK leaves the JTAG block on general routing (`tckutap`, 400 loads), not a
    global clock network. Clock skew is 0.375 ns against a short data path next
    to the JTAG block.
  - The fitter already optimises hold on all paths with multi-corner timing on.
  - `obpVMG` had +0.065 ns on the same domain; removing `dmaster` moved placement.
- **The three fixed paths are gone.** But untouched paths moved by up to
  0.35 ns between placements:
  - **GoblinDMA engine, +0.158 ns:** the `t_time` M20K read output, through
    7 logic levels, to `kill_pend`, with −1.04 ns clock skew. It was above
    +0.5 ns in `obpVMG`.
  - **Bad-page map, +0.201 ns:** `pending_page` to the `bad_page` RAM address.
    There is no logic on it; it is the routing of one address to 56+ M20K blocks.
    It is the same class as `owner_write_page` to the `page_owner` address in
    `FruxFy`.
- **What remains in `afi_clk` is two structural classes, not individual
  paths:**
  1. unregistered M20K read outputs feeding logic in the same cycle (`t_time`,
     `page_owner`, `bad_page`);
  2. one address register broadcast to the 1 Mbit page tables, each spread over
     about 64 M20K blocks.
  Both are fixed by the same rule as the EMIF stage: a register at the block
  boundary (RAM output registers; duplicated address registers next to the RAM
  columns).

## Tooling (2026-11-15)

The audit now runs after every `catapult-diag` build and reports through the
build verdict. Rules, warnings and the failure procedure are in
[DESIGN_RULES.md](DESIGN_RULES.md). It was checked against three existing
builds:

| Build | Result |
|---|---|
| `i8Nxyr` | 1 `margin` warning: engine `t_time` path +0.158 ns. The verdict still fails on the TCK hold path (sign-off is separate). |
| `uNJ9VT` | 1 `crossing` warning: the reconfiguration-driver reset crossing that failed removal, found before any constraint existed |
| `obpVMG` | Refused: 4 DDR IP SDC files are missing because their generation directory was pruned. The earlier audit above was valid (13 SDC files read). |

Running `quartus_sta -t` from outside the project directory also drops the
EMIF SDCs silently and gave slacks of −1.97 ns. The Tcl now changes into the
project directory itself.

## Quartus Design Assistant

Tried once on `i8Nxyr`. It is read-only and took 40 s:

```
cd build/<b>/project && quartus_drc catapult_diag --post_fit=on --write_settings_files=off
```

It reported 20 critical, 1,699 high and 30 medium violations.

- **Most of it is noise.**
  - D101/D103 (unsynchronised CDC data, 931 items): it doesn't recognise
    bundled-data or Gray crossings, which the audit's `crossing` check
    covers with the real constraints.
  - S104/C101/C103 (around 500 items): inside Intel's DDR PHY.
- **A few items are useful:**
  - C105 named `altera_internal_jtag~TCKUTAP` as a non-global clock. That
    is the cause of the `i8Nxyr` hold failure (rule 6).
  - R101 and A103 point at the combinational `hip_npor` reset path.
  - S102 lists registers of ours where one source drives both a
    synchronous and an asynchronous port: GoblinDMA `engine_rst_n`,
    `allocation_mailbox`, `page_map_probe_cdc`.

Decision: it is not part of the build. It is an occasional review aid for
these rules on our hierarchies, not a gate.

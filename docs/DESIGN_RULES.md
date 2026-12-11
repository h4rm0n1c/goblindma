# Design rules and the timing-failure procedure

These rules come from the 2026-11-15 audit of the GoblinDMA/DDR builds
([TIMING_AUDIT.md](TIMING_AUDIT.md)). Every thin margin and failed build from
`dJwMgh` to `i8Nxyr` broke one of them. They apply to all new or changed RTL
and constraints. Code review checks them. The build's timing audit checks the
ones it can measure.

**Sign-off is unchanged:** every operating corner passes setup, hold, recovery
and removal. Positive slack of any size is valid, because Intel's timing models
are guard-banded. Thin margin does not make a passing image unreliable. It makes
the next build less predictable, so it is fixed by design in the next change, not
chased build after build.

## Rules

| # | Rule | Why | Checked by |
|---|---|---|---|
| 1 | **Register every port into and out of Intel IP**, in both directions (EMIF Avalon, PCIe HIP Avalon-ST, reconfiguration). Use a skid or two-entry stage where waitrequest or ready is combinational. | Intel's interfaces are combinational on their side. Our logic in front of them shares one cycle with their internal paths. This was the EMIF problem until `ddr_emif_command_stage`. | review; audit `margin` |
| 2 | **Register RAM (M20K) outputs before logic.** Use the RAM's output register, or a flop next to it, before any compare, mux or enable. | An unregistered M20K read spends most of the cycle before the logic starts (`t_time`, `page_owner`, `bad_page`). | review; audit `margin` |
| 3 | **No compare or handshake may decide, in the same cycle, whether a wide register loads.** Register the decision, then load. A wide data register gets its own simple load enable. | The 512-bit enable fan-out sits behind the compare's logic levels (guard `response_readdata`, BIST fault capture, admission reject). | review; audit `margin` |
| 4 | **Large tables get address registers next to the RAM.** Duplicate the address register for a table spread over many M20K columns, and keep the duplicates (`preserve`). | One address register broadcast to about 60 M20Ks is pure routing delay (`bad_page`, `page_owner`). | review; audit `margin` |
| 5 | **Every clock crossing goes through our synchronizer or handshake modules, with a named constraint**: a synchronizer cut, or a bundled-data `set_max_delay` plus a hold cut. This includes reset synchronizers inside Intel IP fed from another clock. | Without an exception, the analyser times a crossing against an arbitrary edge pair, and placement decides pass or fail (the `uNJ9VT` removal failure). | audit `crossing` |
| 6 | **No debug JTAG masters in the product image.** Generate the EMIF with `DDR_SEQ_DEBUG=0` (the default in `build-catapult-diag.sh`). The controller's ECC CSRs are read in fabric (`CTL_CSR_CONNECTION=EXPORT`, `ddr_ecc_csr_reader`, GoblinDMA BAR2 0x054..0x068) instead of through the JTAG master `if_csr_m0`. | TCK runs on general routing. Its hold timing depends on placement, and the masters add logic that nothing uses (`i8Nxyr`). | review; audit `margin` on `altera_reserved_tck` |

A constraint is part of the design. Each exception names exact registers, says
why it is correct in a comment, and raises a critical warning if its pattern
ever matches nothing (see `pcie1_inventory.sdc`).

## The timing audit

`scripts/timing-audit.sh <build_dir>` runs after every `catapult-diag` build.
It reads the timing database only, never programs hardware, and never fails
the build.

1. `timing-audit.tcl` covers every corner. It writes paths under 1.0 ns
   (setup/recovery) or 0.5 ns (hold/removal), worst slack per clock, every
   timed path between clocks with different root sources, `check_timing` and
   the unconstrained-path report.
2. The script checks that the audit read exactly the SDC files listed in the
   build's sign-off STA report. If it didn't, it discards the results and fails
   loudly. A project analysed with missing generated IP silently loses its
   EMIF constraints and gives meaningless slacks.
3. `timing-audit-summary.py` groups paths by source and destination block and
   writes `timing-audit/summary.txt` and `warnings.json`. The warnings are:
   - **`margin`**: a setup/recovery block group under 0.2 ns; more than 0.25 ns
     below the baseline; or newly under 0.75 ns.
   - **`crossing`**: a timed path between unrelated clocks whose only
     constraint is the default edge relationship (rule 5).
   - **`ours`**: a `check_timing` finding (no clock, multiple clocks,
     inconsistent multicycle) outside the Intel IP hierarchies.
   - **`constraint`**: a filter in our SDC that matched in the baseline but
     matches nothing now, for example a renamed register that has silently
     lost its CDC exception. Filters that match nothing in both builds are
     listed but not warned: the shared SDCs also cover features absent from
     some images.

   Reviewed, intentional items are listed with their reason in `ALLOWED` in
   the summary script. They are printed as `allowed`, not warned.
4. `catapult-status.py verdict` reports the warnings next to pass/fail.

**Baseline.** `build/timing-audit-baseline` points to the audit of the last
image that loaded and passed on the card. Move it only after such a run:

```
scripts/timing-audit.sh --set-baseline build/catapult-diag.<id>
```

The baseline is `0CzORQ` (loaded 2026-11-15; reset trial and DMA sweep
passed). Its predecessor `obpVMG` can't be re-audited: the build-directory pruner deleted its DDR IP generation
(`build/ddr3-bist.DYuLX3`), and the audit refuses an analysis with missing
SDC files. The pruner now keeps any directory a kept project references. 

## When a build fails timing, or the audit warns

1. **Audit.** Read the summary and the failing paths: source, destination,
   clocks, logic levels, skew. Don't change anything yet.
2. **Classify.** Decide whose it is:
   - **ours**: our RTL breaks a rule above;
   - **IP**: inside an Intel block with its own constraints;
   - **constraint**: a crossing or exception that is missing or wrong.

   Find the rule it breaks.
3. **Fix the class, not the path.** Apply the rule wherever the same pattern
   exists in the block being changed. Don't patch only the one path the fitter
   reported this time.
4. **Simulate.** Run the block's suites in Icarus and Verilator, including the
   real-DDR engine bench when the DDR path changes. Add a check for the
   behaviour the fix could break.
5. **Build once.**
6. **If it fails on something else, stop and report.** Give the result, its
   class and the smallest standard way back onto the agreed plan (including any
   image that already passed). Don't start a new redesign or a second fix
   without agreement.

No seed sweeps, no fitter-effort tuning and no LogicLock floorplanning to get
past a failure. They hide the cause and stop working at the next change.

Quartus Design Assistant: see the evaluation in [TIMING_AUDIT.md](TIMING_AUDIT.md#quartus-design-assistant).

## Pre-fit prediction (measured 2026-11-27)

`scripts/timing-predict.py` predicts post-fit slack from a post-synthesis
netlist (`scripts/timing-premap.tcl ... post_map`) and an earlier fit's die
map. Its model: a constant, plus logic levels, plus column and row distance
between the path's ends in the earlier placement, plus RAM/DSP end terms.
Calibration data is in `build/timing-model/`: worst paths per endpoint from
fits 10, 11 and 12 (BRxheS, LREdjl, 46Pi9k), post-synthesis and post-fit.

Result: **it does not beat the previous fit's slack, so it is not part of the
flow.**

| Test | Path delay error | Failing groups caught in top 100 |
|---|---|---|
| Fit 10 placement → fit 11 | 0.64 ns RMS | model 6/13, previous fit's slack 10/13 |
| Fit 11 placement → fit 12 | 0.62 ns RMS | fit 12 had no failing groups; near (<0.3 ns): model 3/4, previous fit's slack 4/4 |
| Fit 12's own placement (upper bound) | 0.51 ns RMS | median error 0.3 ns, 90th percentile 0.7-1.4 ns |

Margins that matter are 0.1-0.3 ns. Even the true placement leaves about
0.5 ns of routing detail that levels and distance can't see. The
post-synthesis delay estimate alone is off by 3.2-3.6 ns RMS.

The structural flags are a review aid, not a predictor. A group is flagged
DEEP when it has more than 0.6 logic levels per ns of clock period, and FAR
when its ends sat more than 40 columns plus rows apart. In fit 11, 9 of 13
failing groups (69 %) carried one of these flags, against 30 % of all 832
groups.

Use, in this order:

1. the previous fit's near-critical list;
2. DEEP and FAR flags on blocks being changed;
3. the rules above.

Quartus note: `quartus_sta` ignores `-post_map` on a fitted project, with
Critical Warning 332199. It then analyses the fitted netlist instead. Copy
the project and delete `db/*.cmp.*`, `*.tiscmp.*`, `*.asm.*` and `*.sta.*`
first (`build/timing-model/dumps.sh`).

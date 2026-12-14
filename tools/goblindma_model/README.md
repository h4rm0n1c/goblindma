# GoblinDMA cycle model

Cycle-level throughput model of the DMA: v1 as built (a register-level port of
the data movers, the edge TX former and the bench's root-port model), the
2026-11-14 first-pass v2, and v2 revision 2
([docs/GOBLINDMA_V2_DESIGN_REV2.md](../../docs/GOBLINDMA_V2_DESIGN_REV2.md)).
Python 3 standard library only; no hardware, no simulator.

Run: `python3 tools/goblindma_model/run.py` (about 6 minutes). `--gate` runs the
v1 reproduction gate alone (about 30 seconds); `--first-pass` adds the
first-pass v2 tables. Exit status 1 if the gate fails.

- `goblindma_model.py`: v1 and first-pass v2. `run()` replays the `+perf`
  sequence of `tests/goblindma/goblindma_engine_tb.sv`; `steady()` gives the
  large-descriptor rate.
- `goblindma_v2r2.py`: `DdrCard`, the DMA's DDR line port as the card presents
  it (lease adapter, fast path, command stage, UniPHY controller with refresh
  and DQS tracking, bank changes, read/write turnaround); `EngineV2R2`, both
  channels at once with the DDR turn scheduler; `run2()`; `ddr_bench()`.
- `run.py`: references, the gate, the DdrCard check, the both-directions
  check of v1.5 against the RTL bench and the card (`--duplex`, sections 1f
  and 1g), bounds, the v1 limit ranking and the rev-2 predictions.
- `run_duplex_v1()` in `goblindma_v2r2.py`: two v1.5 channels on one line
  port (as built, or with the step-1 turn arbiter), as `goblindma-tool
  --duplex` drives them.

References in `run.py`:

- Verilator `+perf`: `build/vdma-perf.UKEekO/perf*.log` (before the mover fix),
  `build/vdma-v2-design/ref-after-*.log` (after), and
  `build/goblindma-v2-rev2/ref/ref-v15-*.log` (today's v1.5 RTL, 2026-11-16).
- Card: image 0CzORQ, evidence
  `20261116-goblindma-0CzORQ-ddr-stall-split` on the RAID.
- Both directions: card runs `20261116-goblindma-0CzORQ-duplex`; RTL bench
  `build/goblindma-v2-rev2/duplex-sim/RESULTS.txt` (real v1.5 RTL and Intel's
  controller, Verilator).
- `DdrCard` constants: the controller-in-the-loop simulation
  `build/goblindma-v2-rev2/trk-sim/` (Intel's generated controller and
  sequencer referenced in place, behind our lease adapter, fast path and
  command stage). They are not fitted to card throughput.

The pre-fix movers are reconstructed from `docs/GOBLINDMA_ENGINE.md`; that RTL
was not preserved.

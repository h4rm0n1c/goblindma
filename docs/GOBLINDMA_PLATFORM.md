# GoblinDMA in the platform image

Status (2026-11-14): the video DMA (`goblindma_top`) is wired into the composite
platform image with the Avalon-ST HIP. The image compiles and meets timing
in every domain (`C2YqM3`, see **Build**). The DDR lease adapter passes in
Icarus and Verilator against the real memory service. Loaded on the card
2026-11-14: link, BARs and read-only registers pass (see **On the card**). Spec:
[GOBLINDMA_SPEC](GOBLINDMA_SPEC.md). Blocks:
[EDGE](GOBLINDMA_EDGE.md), [ENGINE](GOBLINDMA_ENGINE.md),
[CTRL](GOBLINDMA_CTRL.md).

Build: `make catapult-diag-goblindma-build` (`CATAPULT_GOBLINDMA=1`). It is build
only and never programs hardware.

## What changes from the native Gen3 DMA image

| | Native Gen3 DMA (`CATAPULT_DDR_DMA_TARGET=1`) | Video DMA (`CATAPULT_GOBLINDMA=1`) |
| --- | --- | --- |
| HIP | `altera_pcie_256_hip_avmm` with Intel's soft AVMM DMA | `altera_pcie_sv_hip_ast`, Avalon-ST 256 |
| BAR0 | Qsys Rxm to platform control | `goblindma_ctrl`'s Avalon-MM master, through the exported `goblindma_bar0` bridge, to the same platform slaves |
| BAR2 | native descriptor controller and mailbox | `goblindma_ctrl` registers (64 KiB) |
| DDR path | BAR0 page window, aperture gate, `ddr_line_cdc` (250 to AFI), `ddr_page_admission_lookup` | `goblindma_ddr_lease` on the AFI clock, no crossing |
| Window registers | drive the aperture | present in `platform_control` and inert (busy reads 0) |

Unchanged: the memory service, the line fast path, allocation, health,
events, QSFP and temperature services, the HIP X0 placement and the IDs
(`0x1172:0x0001`).

## HIP (Avalon-ST 256)

Quartus 25.1 ships the Stratix V Avalon-ST HIP's HDL and parameter Tcl but
lists the component as outdated. It has no `_hw.tcl`.
`scripts/make-sv-hip-ast-component.py` recreates one from the Arria V GZ
wrapper, which uses the same HDL top and Tcl, and renames only the family.
`build-pcie-x1.sh` uses the same method for the AVMM HIP. Nothing under the
Quartus installation is modified.

`scripts/prepare-gen3-goblindma-platform-seed.py` composes the seed:

- **Source:** Intel's `pcie_de_gen3_x8_ast256.qsys` example, with its
  application removed.
- **Probe parameters:** every HIP parameter it shares with our Gen3 probe
  (built from Intel's `pcie_de_ep_dma_g3x8` example design, which is not
  included) takes the probe's value. That probe holds Gen3 x8 on our card
  (CONFIRMED, 2026-11-11).
- **Factory equalisation:** all 217 entries of the equalisation list decoded
  from the card's factory image (board reference,
  `hardware/platform/project/gen3_eq_params.txt`) are set as HIP parameters.
  The native image instead sets them with a QSF `set_parameter`.
- **BARs:** BAR0 and BAR2 are 32-bit non-prefetchable, 64 KiB each (goblindma
  `RQ_ADDR_BITS = 16`). All other BARs are off.
- **Other settings:** MPS 256 B; MSI multi-message 4 (two vectors used);
  `rx_st_be` off.
- **Exports:** the streaming, credit, configuration, MSI, power-management,
  LMI and reset interfaces. `coreclkout_hip` clocks `pld_clk`, as in
  Intel's example.

`scripts/generate-platform-qsys.py` (`PLATFORM_GOBLINDMA=1`) adds the
`goblindma_bar0` bridge on the control clock. It moves every former `Rxm_BAR0`
route to that bridge and fails if any AVMM route is left.

## Clocks and resets

| Domain | Clock | goblindma | Reset |
| --- | --- | --- | --- |
| 250 MHz | HIP `coreclkout_hip` | edge | `goblindma_reset250` |
| 200 MHz | EMIF AFI clock | engine, line port, lease adapter | `goblindma_reset200` (goblindma); AFI reset (adapter) |
| 125 MHz | board clock (`ctrl_clk`) | registers, BAR0 master | `goblindma_reset125` |

The three goblindma resets are asserted by `hip_npor_n` or the HIP's
`reset_status`, which Intel's example application also uses. They are
released through `pcie_reset_release_sync`.

The resets do not include the AFI reset. MMIO must answer while DDR is
still calibrating; the fast path refuses lines until the memory service is
qualified (error 3).

`pld_core_ready` follows `serdes_pll_locked`, and `pme_to_cr` follows
`pme_to_sr`, both as in Intel's example. `rxfc_cplbuf_ovf` is tied low
because the HIP is generated without that output.

## DDR lease adapter (`goblindma_ddr_lease`)

The memory service stays the only page authority
([DDR_LINE_FABRIC](DDR_LINE_FABRIC.md)):

- Each line's page needs a lease: an admission answer that the page is
  allocated to the DMA client and healthy, tagged with the admission
  generation.
- The fast path accepts a line only if the lease is ok and its generation is
  current; otherwise it answers error 6.
- The adapter keeps one positive lease per direction. One lookup therefore
  serves a 4 KiB page for each of the interleaved H2C and C2H streams.
- A refusal is never cached. Allocation can grant a page without moving the
  generation.
- Read responses are credited: at most 256 outstanding, held in an M20K FIFO.
  This is needed because the fast path never waits for response space.
- **Flush:** `ln_flush` is the engine reset (a PCIe reset or the BAR2 engine
  reset). While it is asserted, and until every line already issued has been
  answered, the adapter accepts nothing. It discards those responses and
  write reports, so none reaches the next engine session.
- Nothing is accepted while the adapter's AFI reset is held.

Bench: `scripts/sim-goblindma-ddr-lease.sh` (part of `make check`). It runs the
real memory service, fault manager and fast path with an EMIF model, in both
simulators. Covered: streams, interleave, a 2000-operation random mix,
refusal of foreign and unallocated pages, a grant after a refusal,
mid-stream retirement, the credit limit, a flush with up to 63 reads in
flight, and acceptance during reset. Mutation runs caught seven of eight
seeded faults. The survivor (the answer id is not checked) is unreachable in
practice.

## Constraints

`build-catapult-diag.sh` adds the following for goblindma:

- `goblindma_edge.sdc` and `goblindma_ctrl.sdc`, scoped to `*pcie_status|goblindma|...`.
- A cut of only the asynchronous clear pins of the three goblindma reset
  synchronisers. The script requires exactly six such pins.
- A cut between the HIP core clock and the PCIe reconfiguration driver, in
  both directions.
  - Intel's AVMM example SDC instead cut `board_clk125` to `coreclkout`
    entirely, for that driver. Doing so here would hide goblindma's 250/125 MHz
    crossings and void their skew bounds, so that SDC is not used.
- Not used: the window-mirror, line-CDC and admission-lookup sections.

After the fit, `check-line-fabric-cdc.tcl` runs with pattern `\|goblindma\|` and
count 22 (21 before the 2.5 event MSI, 20 before v1.5). It checks goblindma's
net-delay constraints (14 FIFO Gray buses, 7 mirror words including the v1.5
`posted_mirror`, and the 2.5 event MSI vector `evt_vec` -> `evt_num250`) and all
max-skew results in every corner.

## Build

`C2YqM3` (2026-11-14, seed 2, `CATAPULT_GOBLINDMA=1`): **timing PASS** on the
first clean compile. The `catapult-status` verdict reports no problems.

| Check | Result |
| --- | --- |
| Worst slack, all corners | setup +0.275, hold +0.035, recovery +0.800, removal +0.079 ns |
| Setup by clock (slow 85 °C) | coreclkout (250 MHz) +0.883, AFI (200 MHz) +0.299, board 125 MHz +1.974 ns |
| goblindma CDC (`check-line-fabric-cdc.tcl`, `\|goblindma\|` 20) | PASS: 20 net-delay constraints, worst slack +0.992 ns; skew worst +1.577 ns |
| Unconstrained clocks | 0 |
| Size | 20,823 ALMs (12 %), 332 M20K (16 %) |
| SOF | `8ebdf073f4b5f79494e265471ea2e4b3de1ee9b0fef67a7651dada634d0ea350`; reviewed and loaded 2026-11-14 |

### v1.5 build

`dJwMgh` (2026-11-15, `CATAPULT_GOBLINDMA=1`, GoblinDMA v1.5): **timing PASS**.
The verdict passes, with 0 critical warnings and the same unconstrained
profile as `1HNa59`. Its inputs are hashed in
`build/catapult-diag.dJwMgh/SOURCE_MANIFEST.txt`. Loaded 2026-11-15 over
volatile JTAG: inspect, live DMA and the 16 MiB sweep pass (16 MiB descriptors
2847 / 3485 MB/s h2c / c2h); the reset trial fails (C2H drain defect, see
[GOBLINDMA_ENGINE](GOBLINDMA_ENGINE.md) phase 8i). Superseded by the drain-fix
build.

Drain-fix build `0xdEnb` (seed 2): **timing FAIL**, setup −0.122 ns (TNS
−4.67) on `afi_clk`; not loaded. Every failing path ends at the 512-bit
`response_readdata` register of `ddr_page_access_guard`: fast-path command
(`read_sources` count → room compare → `fast_cmd`) → EMIF `avl_write` → the
controller's combinational waitrequest → the guard's `MEMORY_ISSUE` state,
which zeroed `response_readdata` when a write was accepted. That made the
waitrequest drive the enable of 512 registers. `dJwMgh` passed the same path
by only 0.166 ns. Fix (2026-11-15): the guard clears `response_readdata` on
entry to `MEMORY_ISSUE` instead (the data is only read with `response_valid`),
so nothing in that state loads the register. No seed sweep.

`IOBGSs` (2026-11-15, seed 2, drain fix + guard fix): **timing PASS**, setup
+0.128, hold +0.032, recovery +1.010, removal +0.076 ns; 0 critical warnings;
HIP X0; goblindma CDC (21) PASS (net delay +0.475, skew +1.259 ns); 21,031
ALMs. SOF `124d670eb962875d10b826db1e405e683a884e3181f6f4b3d0b5f14f5e7d2829`;
inputs in `build/catapult-diag.IOBGSs/SOURCE_MANIFEST.txt` (differs from
`dJwMgh` only in `goblindma_channel.sv` and `ddr_page_access_guard.sv`). The
guard path is gone from the worst list. Worst is now the other half of the same
structure: `ddr_line_fast_path` tracker `count` → room compare → `fast_cmd`
into the EMIF controller's command logic (+0.128). Registering the room flag
would remove it; next platform timing change. Following paths are ordinary
(goblindma control mirror → channel 1 +0.172, engine timer RAM +0.186). Loaded 2026-11-15: inspect, live DMA and the 60-round reset trial pass
(evidence `20261115-goblindma-v15-IOBGSs-load-run`).

`FruxFy` (2026-11-15, seed 2, `IOBGSs` + registered fast-path room flag):
timing PASS but thinner: setup +0.025, hold +0.034, recovery +0.783, removal
+0.011 ns; CDC (21) PASS; 21,128 ALMs; SOF `2dd111b3df07…`. Not loaded. The
room path is gone. The new worst is `ddr_multi_client_memory_service`
`owner_write_page` → `page_owner` RAM address (+0.025, one register to one RAM:
routing only). Next come several of our control signals that gate the EMIF
command and reach the controller's logic combinationally: `replay_done`
(+0.075), fast path `fault_q` (+0.102), guard `runtime_fault_pending`
(+0.140). Three builds with small, unrelated changes moved the worst slack
between +0.166 and +0.025 ns: the `afi_clk` domain around the EMIF command
interface is at its limit. The structural fix is a registered command stage
(skid buffer) between our logic and the EMIF Avalon port, not further
point fixes.

| Check | Result |
| --- | --- |
| Worst slack, all corners | setup +0.166, hold +0.035, recovery +0.861, removal +0.078 ns |
| goblindma CDC (`\|goblindma\|` 21) | PASS: worst net-delay slack +0.522 ns; skew worst +1.324 ns. The first run expected 20 and failed on the count only; it was re-run on the same project after the count update |
| Size | 20,977 ALMs (12 %): +335 ALMs and +667 registers over `1HNa59` |
| SOF | `4436b9968207224087a73b3a33b25ba1b6a218faf611fcd7b1407bed1b32e320` |

The same Gen3 platform with Intel's AVMM DMA failed at 250 MHz on every seed
and partition. This image meets timing with margin in every domain.

The two earlier compiles failed. Both failures were constraint gaps; neither
was a logic path:

1. **`pLK8vS`, the fitter stopped (SDC error).** The goblindma constraints ran
   before `derive_pll_clocks`, so the HIP clock did not exist yet. They now
   live in `catapult_goblindma.sdc`, read after the DDR SDC.
2. **`HpGc8Z`, setup −4.678 and hold −0.032 ns.**
   - **Gray-pointer MSB merge:** the top bit of a Gray pointer equals the
     binary pointer's top bit. Synthesis merged `wptr_gray[MSB]` into
     `wptr[MSB]`, which put that bit's launch outside the `-from *wptr_gray[*]`
     constraints. `async_fifo` now preserves its Gray pointer registers. The
     same applies to `ddr_line_cdc` in the native image.
   - **PMA-testbus clocks:** Intel's asynchronous PMA-testbus clock group, in
     the base SDC, was read before those clocks existed. It is repeated in
     `catapult_goblindma.sdc`.

## On the card

2026-11-14 07:22 UTC, volatile JTAG load via `catapult-card.py load --read none
--hold 60` (CONFIRMED on our card):

| Check | Result |
| --- | --- |
| Link | Gen3 x8 before and after; 60 s hold, 240/240 samples good |
| Identity | `1172:0001`, class `ff0000` |
| BARs | BAR0 and BAR2, 64 KiB each, 32-bit non-prefetchable |
| MSI | 4 vectors offered, 64-bit |
| MPS / MRRS | 128 B / 512 B negotiated; CAPS reports the same codes |
| `vdma-tool --inspect` (pre-rename tool) | `ID` "VDMA", version 1.0; CAPS 2 channels, 32 tags; BUSDEV `0x40` (bus 2, device 0); STATUS `0x20000007` (both channels and engine idle, no errors, 32 usable tags); counters zero |
| BAR0 | header `PTAC`, ABI 7; health `0x00000f03` (ready; degraded by the known retired DDR pages, as on 2026-11-11) |
| Kernel | re-enumeration and vfio enable only; no AER or other errors |

**First DMA 2026-11-14 15:37 (CONFIRMED):** `goblindma-tool --live 0000:02:00.0 4096` passed: 4 KiB host to DDR (page 0x1) and back, data identical; stop verified, bus mastering off; link stayed Gen3 x8, root AER flags unchanged, no kernel messages. 55.7 / 68.1 MB/s, one 4 KiB descriptor per direction, so this measures latency (about 70 µs including the 2 µs poll sleep), not throughput. Evidence `live-4096/` in the same checkpoint.

Sweep 15:41 (stop on first failure; status and root AER after each size), all PASS:

| Size | Host to card (H2C) | Card to host (C2H) |
| --- | --- | --- |
| 4 KiB | 55.7 MB/s | 68.1 MB/s |
| 64 KiB | 1,065 MB/s | 1,079 MB/s |
| 1 MiB | 1,102 MB/s | 1,532 MB/s |
| 16 MiB | 1,181 MB/s | 1,767 MB/s |


Evidence: `<archive>`.

## Open before hardware

1. **Host library:** VFIO userspace against the BAR2 register map
   ([GOBLINDMA_CTRL](GOBLINDMA_CTRL.md)), then the FFmpeg plugin.
2. **Engine timeout while DDR is not ready:** the engine sees no answer for
   lines the adapter will not accept. Host software must wait for memory
   ready (platform health) before enabling channels.
3. **On the card:** link, BARs, registers and a 4 KiB round trip pass.
   Throughput sweep passes up to 16 MiB (1.18 / 1.77 GB/s).
   Open: the throughput limiter, MSI, timeout and reset recovery.

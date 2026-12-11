# AV1 platform candidate: Gen2 x8 PCIe and DDR DMA trial

## Result

**Build confirmed; hardware qualification failed before DMA.** Quartus 25.1
built the composite PCIe/DDR DMA candidate with a Gen2 x8 HIP. The SOF is
`90a1e06c12e03148876f1b8f9345a843e4d846eeefc89c4363a734839d4258f8`.
Quartus reported zero errors and 315 warnings. Icarus and Verilator both passed
the generated-DMA width simulation for 16-byte beats and 1/4/127-beat bursts.
This simulation does not include the PCIe PHY, host link training, or DDR.

The reviewed volatile JTAG load completed. The host then reported Gen2 x2,
below the runner's required Gen2 x8. The runner aborted before BAR access or
DMA, restored the known ABI 0.7 SOF (`8a16ea308a950952e899c5c42c49ab4b25f25f6776db97ffd732c8ad5ad52477`),
and confirmed its cleanup. No payload DMA ran.

After a true host power cycle, the FPGA returned to factory `1414:b100` and
both root port and endpoint reported Gen3 x8. This is **CONFIRMED** host
evidence that the cold startup path restores the factory image in this setup.
The RAID adapter remained bound to `aacraid` and `<host-storage>` stayed
mounted.

A separate guarded link-only trial loaded the same candidate again. The root
port initially reported Gen2 x8, then alternated between Gen2 x8, Gen1 x8 and
link down while LTSSM training remained asserted. After a PCI rescan, the
endpoint config space disappeared before the BAR2 inventory PIO could be read.
The runner skipped PIO and DMA, loaded the exact ABI 0.7 rollback image, and
confirmed stable Gen1 x8 with the endpoint unbound and PCI command disabled.
The RAID adapter and mount remained available. This is **CONFIRMED** host
evidence of unstable candidate link training and successful rollback. It does
not identify the cause. No configuration-flash or EEPROM write was made.

## Lane evidence

The generated Qsys has `lane_mask_hwtcl=x8` and
`gen123_lane_rate_mode_hwtcl=Gen2 (5.0 Gbps)`. The composite build uses the
PCIe1 inventory QSF. Quartus fit output assigns all eight RX and TX lanes;
the package pins match the earlier PCIe1 x8 QSF. This is **CONFIRMED build
evidence**, not proof that all eight lanes trained. The host's x2 result is the
only measurement of the candidate's negotiated width. The `DUT`, transceiver
reconfiguration and PCIe reconfiguration-driver module definitions in this
Qsys match the saved October17 x8-capable build exactly. That earlier build was
tested on the x1 riser, so it did not qualify x8 on a full slot. The current
failure is not explained by a different x8 lane mask or HIP rate setting.
The candidate's read-only inventory PIO is at BAR2 offsets `0x6000` through
`0x6070`; word 2 at `0x6020` contains HIP lane activity, LTSSM, DLUP, PERST,
and reset-ready fields. Attempt 03 could not capture this word because link
training repeatedly dropped the endpoint and its config space vanished after
rescan. The diagnostic runner's short link wait also accepted a sample with
LTSSM training still asserted; a future reader must wait for a stable,
non-training link and endpoint config-space presence before BAR access. Its
lane-activity field is only four bits, so it may narrow the diagnosis without
identifying all eight RX lanes.

## Next gate

Attempt 04 later proved that a live JTAG reconfiguration from a working Gen1
x8 link did not recover the candidate link. Attempts 08–10 then investigated
reset signals while the host link was already down. The next gate is therefore
to determine how to test a candidate configured before BIOS scans PCIe. Review
the recovered flash/image layout and fallback evidence; do not infer flash-boot
behavior from a post-boot JTAG load or the stale attempt-10 capture. Keep
bus mastering off and DMA disabled until a stable candidate link is established.

## PCIe-only isolation build

To separate the PCIe link from the DDR/DMA system, a standalone PCIe1 Gen2 x8
control was built from fresh directories. The first run found and fixed an
allocation tie-off compile issue, then found a PMA testbus clock-name escaping
issue in the installed generated SDC. The second run added the confirmed LED0
pad A11 assignment and removed the negative PMA-to-reconfiguration setup paths
with a narrowly scoped asynchronous clock group for the literal vendor testbus
clock. A separate 100 MHz boot timer to HIP-reset crossing then showed
negative recovery slack. The source now asynchronously asserts HIP reset and
uses a two-stage synchronous release on exported `coreclkout`.

The latest full Quartus 25.1 compile completed with zero errors and 293
warnings. Its SOF is
`build/pcie-x1.Vf8ayv/quartus/pcie1_inventory.sof`, SHA256
`5b28584a67f12da8ceb67e7180b9c363a221aad4528a3862d0dd6a38b2d59eb8`.
Fit used 6,541 ALMs, 9,444 registers, 32 RAM blocks, zero DSP blocks and eight
PCIe transceiver lanes. Four-corner worst slacks (slow/hot, slow/cold,
fast/hot, fast/cold) are:

| Check | Slow/hot | Slow/cold | Fast/hot | Fast/cold |
| --- | ---: | ---: | ---: | ---: |
| Setup | +0.448 ns | +0.905 ns | +1.563 ns | +1.846 ns |
| Hold | +0.159 ns | +0.151 ns | +0.052 ns | +0.045 ns |
| Recovery | +1.165 ns | +1.558 ns | +1.910 ns | +2.061 ns |
| Removal | +0.200 ns | +0.196 ns | +0.111 ns | +0.135 ns |

The former negative HIP recovery path is therefore closed in the timing
model. This does not prove the link is stable on the card. Quartus still marks
the design not fully constrained: JTAG TDI/TMS have no input delays, PERST is
partially constrained, TDO and LED0 have no output delays, and vendor-generated
illegal-clock warnings remain. This is PCIe-isolation timing evidence, not
whole-card timing signoff.

### PCIe-only link trial

The exact-image review, candidate SOF and ABI0.7 rollback SOF are preserved in
`<archive>`.
The link-only runner requires 12 consecutive 250-ms samples with the expected
speed/width, DLL active and Training clear at both root and endpoint. Its
host-only unit tests reject wrong speed/width, DLL inactive and Training
asserted, and reset the streak after any bad sample.

The preflight confirmed an active Gen1 x8 root link in 12 samples (`0xf081`).
The volatile candidate load succeeded on JTAG ID `029070DD`. The root link did
not qualify: all 240 samples over 60 seconds reported Gen1, width zero, DLL
inactive and Training clear (`0xd001`). The runner did not rescan the endpoint,
read a BAR, change PCI command, enable BME, or invoke DMA. It reloaded the exact
ABI0.7 SOF by JTAG.

The rollback link did not return to its pretrial Gen1 x8 state. The runner
required Gen1 x8 and isolated the root link after it observed Gen1 x2. Manual
host recovery then cleared only the root Link Disable bit, restoring Link
Control from `0x0050` to its pretrial `0x0040`. The root link trained at Gen1
x2, and Linux enumerated `1172:0001` as downgraded x2. The endpoint is unbound,
its PCI command is `0x0000`, and no BAR access occurred. Root Link Status is
`0xf021`; endpoint Link Status is `0x1021`. The latter does not report DLL
Active, so ABI readiness and data-link operation remain **UNVERIFIED**. The
Adaptec is still bound to `aacraid`, and `<host-storage>` remains mounted from
`/dev/sda1`. No reboot, persistent write, BAR access or DMA occurred.

At the time of attempt 04, the cause of the link loss was unknown. Attempts
08–10 later captured the reset path: HIP reset released and the application
clock ran, while LTSSM remained in Detect with no active lane. This identifies
reset/clock progress but does not identify why the candidate failed live
reconfiguration or predict flash startup. See the interpretation and next
first-boot gate at the end of this record.

Evidence for all four attempts is archived under
`<archive>` with SOFs,
hashes, build reports, source manifests, runner logs and trial results.

## Attempts 08–10: reset capture and warm-boot control

The PCIe-only candidate was rebuilt after the HIP-reset synchronizer was moved
onto the independent PCIe reference clock. HIP `npor` now releases without
waiting for the application clock; application reset is synchronized separately
to `idt_ctrl_clk_clk`. The build completed with zero errors and 302 warnings.
Its SOF SHA256 is
`0d46f78c1bbac9e1967566b03a99629c1b6b89058eb96973fa2c17dd0a47f036`.
The exact ABI0.7 rollback SOF SHA256 is
`8a16ea308a950952e899c5c42c49ab4b25f25f6776db97ffd732c8ad5ad52477`.

Attempt 08 loaded the candidate by volatile JTAG and captured startup status
through SignalTap. The capture confirms `hip_npor_n` rises and
`idt_ctrl_clk_clk` toggles. LTSSM remains `00000` (Detect), lane activity is
zero, current speed is zero and `dlup` remains low. This confirms reset/clock
progress only; the PCIe link did not start. The exact rollback image was
reloaded. Its link also remained down in 80 host samples.

Attempt 09 requested root-port Link Retrain while the candidate was loaded.
Forty subsequent samples remained at `0x1001` (Gen1 speed field, width zero,
DLL inactive, Training clear). Retrain did not start training. The exact
rollback image was restored; the link remained down. No BAR access or DMA took
place.

Attempt 10 warm-booted with the candidate loaded in volatile FPGA SRAM. The
root had no link or endpoint after reboot. SignalTap's later manual capture was
stale: the CSV exactly matched attempt 08, so it is not evidence that the
candidate persisted or that its post-boot internal state was observed. The
exact ABI0.7 rollback image was then loaded by volatile JTAG and the host was
warm-rebooted again as a control. The control also returned without endpoint
`02:00.0`; root `00:03.0` reported Link Status `0x1001`, width zero, DLL
inactive, Training clear and Presence Detect clear. Its Link Disable bit was
clear and target speed was 8 GT/s.

Linux had runtime-suspended root `00:03.0` because the endpoint was absent.
Setting only its runtime power policy to `on` changed it to active but did not
change link status. A secondary-bus rescan also found no endpoint. The policy
was restored to `auto`. Root `00:02.0` independently carries the Adaptec at
Gen1 x8; its `aacraid` driver and `<host-storage>` mount remained healthy.
The association of root `00:03.0` with the FPGA slot is inferred from prior
endpoint enumeration, not a newly verified physical slot map. Full host and
PCIe-tree evidence is preserved in
`<archive>`.

These attempts show that reset release and an active HIP clock are not enough
to start a link when the root port reports no endpoint. They do not establish
whether the image configured from flash before BIOS enumeration would train.
The host runtime-power wake did not recover the current link-down state. Do not
infer the candidate's internal post-boot state from the stale capture. Keep
DMA and BAR access disabled until an endpoint and stable data link are present.

## Intel reset-sequence cross-check

The official [Stratix V Hard IP for PCI Express User Guide, revision 1.5,
section 19, "Recommended Reset Sequence to Avoid Link Training Issues"](https://cdrdv2-public.intel.com/655062/ug-01097-1_5.pdf)
states that link training follows FPGA configuration and transceiver
reconfiguration. Its sequence waits for configuration complete, releases the
transceiver reconfiguration controller reset, waits for `tx_cal_busy` and
`rx_cal_busy` to clear, deasserts `pin_perst` (at least 100 ms assertion for a
plug-in card), waits for `reset_status` to clear, then releases application
logic. Section 10 describes the HIP waiting for `pld_clk_inuse`, releasing
internal resets after 32 clock cycles, and sequencing receiver Detect through
receiver-detect completion and RX signal detect. These signals give us a
diagnostic checklist; they do not identify our failure by themselves.

The generated Qsys wrapper terminates the Transceiver Reconfiguration
Controller's `tx_cal_busy` and `rx_cal_busy` outputs. Attempt 08's SignalTap
file did not capture those outputs, `rx_signaldetect`, `rx_pll_locked`, or
`reset_status`. The installed `ep_g1x1.qsys` seed also leaves the two
calibration outputs unconnected, so this alone is not a deviation from the
vendor example. The attempt-08/10 SignalTap trigger refers to
`boot_reset_done`, which is not a node in the selected top-level RTL; the
attempt-10 CSV exactly repeats attempt 08 and is stale. Treat calibration-busy
monitoring as a diagnostic lead, not a proven design defect.

The latest user-confirmed **host reboot** returned with no endpoint and root
`00:03.0` at width x0. Linux runtime-suspended that root port in D3. This agrees
with attempt 10 but does not identify the running FPGA image. Slot power was
not confirmed removed, so it is not evidence of the QSPI-selected image. The
SignalTap source now triggers on raw PERST using `board_clk125` and records
HIP reset release. The setup command succeeded, but a full fit is still needed
to verify node resolution; the wider list of `reset_status`, `pld_clk_inuse`,
calibration busy, RX detect/lock, LTSSM, lane activity and `dlup` remains the
diagnostic target for a volatile trial. Do not change reset policy without
evidence that isolates a specific sequence defect.

## Interpretation: live reconfiguration, host warm reset, and flash boot

The attempt-04 preflight sampled root Link Status `0xf081` twelve times:
Gen1 x8, DLL active and Training clear. After the volatile JTAG load of the
Gen2 x8 candidate, all 240 samples over 60 seconds were `0xd001`: link down,
DLL inactive and Training clear. This is **CONFIRMED** failure of live JTAG
reconfiguration from an active link. The exact ABI0.7 rollback did not recover
the previous x8 state; it returned at Gen1 x2 and required host Link Disable
recovery. These results apply to in-service reconfiguration and recovery.

They do not establish the cause of the separate host warm-reset failure.
Attempt 10's candidate and ABI0.7 control both returned without an endpoint
after host warm reboot. The latest reboot again shows root link width x0. A
host reboot does not confirm that slot power was removed; therefore these
results do not identify the QSPI-selected image. The factory image has been
observed to cold-boot at Gen3 x8, while the custom candidate has never been
written to configuration flash.

The latest SignalTap export from the earlier trial is unusable: its trigger
references undefined `boot_reset_done` and its CSV exactly repeats attempt 08.
The source file now triggers on the rising edge of top-level `pcie1_perst_n`,
uses independent `board_clk125`, and records the synchronized HIP reset release.
Quartus Signal Tap accepted the setup file with zero errors and warnings during
project generation. A full fit has not yet verified node resolution, and no
new hardware capture exists. Keep this as a diagnostic for a controlled
volatile-reconfiguration test, not as a gate before implementing or qualifying
the normal flash-boot path.

## Consumer PCIe profile and Gen3 IP boundary

The card is now in a full x16 slot. The product target is one endpoint using
the PCIe1 lane group: advertise up to x8 and Gen3, allow normal PCIe link
training to negotiate down to x1 on lane0 and to Gen2 or Gen1 when required.
This is an **INFERRED design target**, not yet a custom-image measurement.
PCIe's LTSSM and the Stratix V HIP perform link training; application RTL
should report negotiated width/rate and gate traffic until the link is stable,
not run a competing manual retry sequence. PCIe2 is not needed for this target:
omit its HIP and leave its transceiver group unused. The current PCIe1 x8 QSF
maps the first physical x8 lane group, including lane0.

Intel's [Stratix V Hard IP guide](https://cdrdv2-public.intel.com/655062/ug-01097-1_5.pdf)
documents x1/x2/x4/x8 at Gen1/2/3, automatic physical-layer training, and the
Gen3 x8 requirement for eleven reconfiguration interfaces plus adaptive
equalization. The Gen3 x8 arrangement also uses two PLLs to switch among Gen1,
Gen2 and Gen3. The installed `altera_pcie_sv_hip_avmm` component in Quartus
25.1 has Gen1/2 x8 variants, but its parameter validation rejects Gen3 x8.
Quartus instead supplies a native Gen3 x8 reference at
`<quartus-install>/ip/altera/altera_pcie/altera_pcie_hip_256_avmm/example_design/sv/pcie_de_ep_dma_g3x8.qsys`.
Qsys generation of that vendor design succeeds for the card's Stratix V part;
it has not yet been reduced to our BAR/control endpoint or run through a full
fit. It includes the Gen3 PCIe reconfiguration driver, eleven-interface
transceiver controller, and AEQ enabled.

The Gen2 x8 emitter had a separate count mismatch: it configured the
transceiver controller for ten interfaces but left the PCIe reconfiguration
driver at the x1 default of one. The vendor Gen2 x8 reference uses eight for
the driver. The emitter now sets eight and checks it in a host-side fixture.
This is a **CONFIRMED source-generation defect**, but it is not yet proven to
be the cause of the earlier unstable-link trials. The legacy generator rejects
`PCIE_GEN3=1` until the native Gen3 x8 source path is implemented. No hardware
was programmed during this offline correction.

### Native Gen3 Qsys integration audit

The installed Gen3 component is `altera_pcie_256_hip_avmm`. The vendor Qsys
example configures its PCIe1-equivalent HIP for x8/Gen3 with eleven interfaces
on both the PCIe reconfiguration driver and transceiver controller. The native
component has BAR0/BAR2 masters, a 32-bit `Txs` Avalon-MM slave, `coreclkout`,
`nreset_status`, and the existing HIP link-status signals. Those interfaces
provide a path to retain the platform's BAR services and host-memory aperture.
The internal PCIe datapath is 256 bits; do not infer the fabric or DDR DMA beat
width from the `Txs` width.

The interrupt interface changes: the legacy component exposes Avalon
`RxmIrq`, while the native component exposes an 82-bit `MSI_Interface` conduit
and an `INTX_Interface`. The vendor example connects its descriptor/DMA
controller to the MSI conduit. Our `dma_0.irq` and platform event path cannot
be wired across by name or width; implement and verify an explicit interrupt
adapter or use the native controller contract. This is a **CONFIRMED vendor-IP
interface difference** and an open integration task, not a card measurement.
The vendor DMA example is not a drop-in replacement for the platform's bounded
DDR/DMA service.

### Integrated Gen3 reference generation check

Quartus 25.1 `qsys-generate` successfully generated the installed
`pcie_de_ep_dma_g3x8_integrated.qsys` for part `5SGSMD5K1F40C1`. The source
selects the native HIP at x8/Gen3, a 256-bit application interface, and the
integrated descriptor controller. It connects the HIP's `dma_rd_master` and
`dma_wr_master` to local on-chip RAM; BAR4 also exposes that RAM. The HIP's
`rd_dcm_master` and `wr_dcm_master` connect to its 32-bit `Txs` interface, and
its internal descriptor table interfaces connect to each other. This is a
vendor DMA example topology, not proof that our page-health DDR target can
replace the RAM without an adapter or that the example's descriptor ABI is
suitable for our Linux driver. The native DMA masters carry 64-bit addresses,
256-bit data, 32 byte enables, and burst counts; the current DDR Avalon target
accepts a 12-bit local address, 64-bit data, and single beats. A combined
burst, width, and address-window adapter must preserve per-operation rejection
and retirement semantics. Qsys width conversion alone would not prove that
contract.

The generated reference keeps BAR0 as 64-bit prefetchable memory, disables
BAR1 as its companion, and uses BAR4 as another 64-bit prefetchable window.
It has demonstration IDs `1172:0001`, class code zero, 128-byte maximum payload,
MSI enabled, and MSI-X disabled. None of those identity, BAR, or payload values
are selected for the Catapult product. Generation logged unresolved
`INTX_Interface`, `MSI_Interface`, `MSIX_Interface`, and `config_tl` conduits,
plus an unconnected Avalon `Cra` slave. It nevertheless emitted Verilog and
reported success; these warnings must be resolved in the adapted Qsys before
fit. Generated files and the log are retained under the ignored
`build/gen3-integrated-reference/` directory.

The integrated native reference sets `internal_controller_hwtcl=1`; the HIP
wrapper then instantiates Quartus's `dma_control`/`altpcie_dynamic_control`
logic. The non-integrated reference instead instantiates a separate `dma_control`
Qsys module and connects it to the HIP's MSI conduit. This controller family
uses descriptor-table programming and separate read/write control windows.

**CONFIRMED from installed vendor RTL, not measured on this card:** the
integrated controller decodes BAR0 address bit 8 to select the write-DMA
register window. Each window uses byte offsets `0x00` source/table base low,
`0x04` source/table base high, `0x08` destination base low, `0x0c` destination
base high, `0x10` last descriptor ID, `0x14` terminal table ID, and `0x18`
control. Register offset `0x1c` reads zero and has no write action. The address
decoder ignores the low two address bits. The default terminal ID is `0x7f`;
descriptor/status tracking arrays have indices `0..127`. A host write to the
last-ID register publishes work. The controller computes the descriptor area
as source/table base plus `0x200`, fetches 32-byte (256-bit) entries, and uses
8-bit unsigned ID subtraction for the number of new entries. Its source
explicitly leaves wrap handling to software. The host must therefore keep IDs
inside `0..127`, avoid producer/consumer wrap ambiguity, and not publish a
partially written descriptor.

The completion path records IDs from the low seven status bits and writes the
value `1` to `source/table base + 4*ID`; it can then issue the MSI address/data
reported by the HIP when MSI is enabled and the completion is marked for MSI.
The read engine's 32-bit status stream raises `valid` for completed, failed,
aborted, paused, and flushed descriptors. It places `desc_completed` in bit 8
and the descriptor ID in bits 7:0, but the internal three-bit reason code is
discarded before this interface. The integrated controller ignores bit 8 and
matches only the low seven ID bits, so it turns failed operations into the same
host update as success. A controller connected to the exposed stream can
instead treat `valid && !bit8` as a generic failure, but cannot recover the
specific hardware error reason. The write engine's visible completion pulses
when it emits the final posted TLP; that is not an acknowledgment from host
memory. `ctrl[0]` selects reporting all descriptor completions versus only
completions marked for MSI. Neither controller source provides a complete
descriptor-timeout or reset/drain contract. Reset clears controller state; it
does not prove host-side queues or DMA traffic are quiesced across a link reset.

Quartus also ships a separate hidden `altera_pcie_descriptor_controller`
example, implemented by `control/altpcieav_desc_control.sv`. Unlike the
integrated controller, it stores the 32-bit status word and has explicit
pause/abort/flush handling, completion records, and independent read/write
register sets. It still uses 7-bit descriptor indices, its performance
counters are hardwired to zero, and it expects status bits 12:10 for
pause/abort/flush even though the Stratix V read engine's exported status
word sets those positions to zero. It is not in either generated Gen3 example
and is not a safe product controller without further reconciliation. It is a
useful reference for control sequencing, not a replacement ABI.

This is enough to reject the integrated example's controller as our public
driver ABI. The native HIP has a documented-in-source custom-controller path:
with `internal_controller_hwtcl=0`, it exposes a 160-bit Avalon-ST command
input and a 32-bit status output for each DMA direction. The installed example
connects those streams to `dma_control`; our controller can own the command
queues and completion records while retaining Intel's PCIe packet engines.
This path still exposes only generic read failure and posted-write emission,
not a rich fault reason or host-memory acknowledgment. The queue contract must
therefore include typed host-visible outcomes (`DONE`, generic `FAILED`,
`TIMEOUT/UNCERTAIN`, and `CANCELLED`), request generations, buffer/page
ownership, and explicit recovery. A timeout or reset must quarantine any host
buffer or DDR page whose access completion cannot be proven. Descriptor fetch,
link loss, and MMIO/interrupt publication must not create false success.

**CONFIRMED from the local RTL and installed HIP component metadata:** the
HIP `dma_rd_master` and `dma_wr_master` Avalon-MM interfaces have no per-transfer
error response. The Catapult DDR target detects rejected or failed DDR
operations, but exports that result as sticky `operation_error_valid/code`.
Today the sticky flag is cleared through the BAR control write at `0x364`
(`CLEA`); it is not tied to a native DMA descriptor. Therefore HIP status alone
cannot define success for a card-to-DDR or DDR-to-card operation. The custom
controller must own the DDR error window, combine its status with the HIP result,
and wait until the DDR target's accepted/outstanding work drains before
publishing completion. A host diagnostic clear must not race this window. Start
with **one total in-flight descriptor across both directions**, not one per
direction, so the shared sticky DDR status has an unambiguous owner. The source
shows the read-DMA status is tied to PCIe completion handling; it does not prove
that every downstream DDR response has drained at that instant. Add concurrent
directions only after the design provides per-request fault attribution or
independent error counters. Reset and timeout must retain an uncertain outcome
even if the sticky status is clear. This is an RTL-derived design constraint;
the native Gen3 HIP/DDR composition has not yet been built or measured.

Direct descriptor fields used by the native data engines are source-confirmed:
`[63:0]` source address, `[127:64]` destination address, `[145:128]` nonzero
length in dwords (maximum `1 MiB - 4`), and `[153:146]` descriptor ID.
The read engine uses host PCIe memory as source and local Avalon-MM memory as
destination. The write engine reverses those address spaces. Addresses must
be dword-aligned. Bit159 selects the write engine's immediate-write mode and
must stay clear for ordinary DMA; bits158:154 are reserved. The 256-bit path
splits long operations at 4-KiB source boundaries. The installed Quartus25.1
Qsys metadata declares three-cycle ready latency on descriptor input; the
Intel16.1 guide says one cycle, so generated metadata for our exact IP version
must govern the controller and its regression. This field map is sufficient
to build direct-descriptor test vectors, not by itself to qualify safe use.

Intel's [V-Series guide](https://docs.altera.com/r/docs/683514/current/v-series-avalon-mm-dma-for-pci-express)
explicitly recommends an external descriptor controller when a custom DMA
programming model is required. Its [external-controller section](https://docs.altera.com/r/docs/683514/current/understanding-the-external-dma-descriptor-controller?contentId=_ZJ5aE4gZEQ6MF1THduBJA)
defines the required descriptor-stream and status/master roles, while its
[descriptor-format section](https://docs.altera.com/r/docs/683514/current/read-dma-and-write-dma-descriptor-format?contentId=ceWJQbbXSuMZaWUkFvEvHQ)
matches the installed engine fields. These documents describe the V-Series IP
family. The local Quartus25.1 RTL and component metadata remain the authority
for this build; the guide's one-cycle ready statement conflicts with this
version's three-cycle Qsys declaration.

The near-term implementation should use the exposed HIP streams and our own
small bounded controller rather than enable either vendor descriptor
controller. Start with one total in-flight operation across both directions
and a small on-chip completion queue; first close the remaining descriptor-
field and status-handshake questions, then prove ready-latency handling,
status ordering, DDR-error attribution, timeouts, reset cancellation, and DDR
page admission in simulation before permitting concurrent directions or
growing outstanding depth. Keep Linux DMA-API mappings, bounds, alignment, and
fences in the shared product ABI. Do not copy the example's 128-entry
assumptions into it. Source locations:
`dynamic_controller/altpcie_dynamic_control.sv`,
`dynamic_controller/dma_controller.sv`, `control/altpcieav_desc_control.sv`,
`rtl/altpcieav_dma_rd.sv`, `rtl/altpcieav_dma_wr_tlpgen_2.sv`, and the
`internal_controller_hwtcl` generate block in
`altpcie_256_hip_avmm_hwtcl.v` under the installed Quartus 25.1 IP tree.

Quartus also installs an `altera_pcie_descriptor_controller` component; it is
not instantiated in either of these two Gen3 reference systems. Its source
describes it as an example controller for this 256-bit HIP, not a generic DMA
engine. Its BAR register map has independent read/write controls and
descriptor-table pointers; the control word includes start, MSI, pause/resume,
abort, flush, and loop bits. The current source hardwires both performance
counters to zero and limits descriptor indexing to seven bits. Treat it as a
separate protocol lead, not a drop-in or product ABI.

The immediate integration design should retain the native Gen3 HIP and
reconfiguration driver, replace the example's local-memory service with an
adapter that preserves DDR page admission, byte enables, address bounds, and
retirement errors, and define the host-facing control and MSI contracts. Keep
the native integrated DMA controller only as an internal transport candidate;
do not publish its BAR register map as our product ABI. Before full integration,
test whether its completion/error behavior and reset handling can be safely
contained. If not, provide our own bounded queues over the HIP DMA programming
interfaces. Then generate and inspect Qsys, simulate the DMA-to-DDR adapter,
and only then run a full fit. Do not treat the 256-bit PCIe interface as a
required DDR beat width: Gen3 x1 still has a lower link ceiling, and the
existing DDR service and health semantics remain authoritative.

The native component parameter file permits maximum widths x2/x4/x8; it does
not offer x1 as a selected maximum width. Intel's Stratix V documentation lists
x1 link configurations and automatic rate negotiation, so the intended x8
maximum with x1 lane0 fallback is consistent with the device capability. It
remains **UNVERIFIED** for this exact native component, pin group, and board
until the lane0-only physical acceptance test passes.

### Next PCIe qualification sequence

Keep one native endpoint at PCIe1 on lane group 0. It must report maximum link
capability x8/8.0 GT/s while allowing the HIP to train narrower and slower
links. First fit and inspect the native Gen3 x8 design. Then qualify Gen3 x8
in the current full slot and Gen3 x1 with only lane0 connected. Test Gen2 and
Gen1 separately by limiting the host link rate. Omit PCIe2 entirely and do not
assign its transceiver group to another IP. After volatile validation, test the
exact configuration image from QSPI before host enumeration; review flash
packaging and rollback before persistent programming. A late SRAM/JTAG failure
does not predict that cold-boot result.


## Offline ASx4 image-size preflight

Quartus Prime 25.1 converted the attempt-10 SOF into an ASx4 RBF. The
uncompressed RBF is 26,724,840 bytes, larger than one observed 16 MiB image
slot. Quartus's conversion option file enabled `BITSTREAM_COMPRESSION=ON`; the
compressed RBF is 7,387,653 bytes, leaving 9,389,563 bytes by size. Intel's
Stratix V handbook states that configuration data can be compressed after
compilation and decompressed during configuration, including non-JTAG modes;
the expected reduction varies by design. This candidate's measured reduction
is larger than the handbook's preliminary typical range.

**Limit:** fitting the byte count does not prove that this RBF is directly
programmable, that its headers/offsets match the card's two-image flash layout,
that the flash loader supports the fitted part, or that the boot selector will
choose it and retain a factory fallback. No JIC/POF was generated and no flash
or EEPROM was programmed. The compressed and uncompressed RBFs, option file,
hashes and result record are preserved under
`<archive>`.

Reference: [Stratix V Device Handbook, Configuration Data Compression](https://www.intel.com/programmable/technical-pdfs/683665.pdf), section 8-38.

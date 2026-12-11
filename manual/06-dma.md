# Host data transfer

CONFIRMED on this card: bounded host-to-DDR-to-host transfers pass at Gen1 x1 and Gen2 x1.
The Gen2 test includes eight isolated 4-KiB pages and 128 full-page integrity iterations.
It checks payloads, guards, page isolation, and mapping cleanup.
It is a diagnostic test, not a production throughput result.

The generated DMA width depends on the image.

| Interface | Native beat | Maximum diagnostic chunk |
| --- | --- | --- |
| Earlier Gen1 path | 8 bytes | 127 beats, 1,016 bytes |
| Current Gen2 path | 16 bytes | 127 beats, 2,032 bytes |

Verify the hardware profile before publishing a DMA address.
Reject a host helper that expects another width.
The combined source exposes the generated profile through versioned fields.
Its bounded combined hardware trial now passes.
Production interface qualification remains open.

The HIP provides two programmable 1-MiB translation windows.
The existing VFIO test restricts its IOVA placement below 1 MiB.
Do not use arbitrary host physical addresses.
Production software needs Linux DMA-API buffers and explicit ownership.
The first host queue must dispatch one hardware command at a time.

## Gen3 status

CONFIRMED on this card on 2026-11-12: Gen3 x8 DMA moved 4 KiB from host memory to an owned DDR page and back.
Our design uses Intel's descriptor controller on BAR2, behind a gate that admits only pages owned by host DMA.
The returned page matched the source, and a guard page stayed unchanged.
DMA to a page not allocated to host DMA failed with error 9 in both directions.
The next owned transfer passed.
Tested image SHA-256 starts `f9e39e39`; evidence: [Gen3 DMA register](https://github.com/h4rm0n1c/x930613-board-reference/blob/main/evidence/2026-11-12-gen3-dma/findings.json).
The host tool and gate RTL are in the [Gen3 DMA snapshot](../README.md).

The descriptor controllers sit at BAR2 `0x000` (read) and `0x100` (write).
Each transfer produces two completions in the BAR2 mailbox: the descriptor fetch, then the payload.
Acknowledge each one by its sequence number.
The controllers keep their table and last pointer between host processes.
Index 127 probably wraps the table address (INFERRED, not card-tested); our tool stops at 126.

On the card both controllers also write 1 to their descriptor table at base + 4 × ID.
Intel's generated simulation shows neither word, so a simulation-only check misses it.
How the read controller's word reaches host memory is UNKNOWN.

### Gen3 throughput

CONFIRMED on this card, medians of 20 transfers each, timed by the host:

| Size | Host to DDR | DDR to host |
| --- | --- | --- |
| 64 B | 7.75 µs | 9.43 µs |
| 256 B | 10.83 µs | 14.81 µs |
| 1 KiB | 21.51 µs | 35.90 µs |
| 4 KiB | 63.0 µs ((card figure omitted)) | 119.0 µs ((card figure omitted)) |

Each descriptor fetch took 2.44 µs.
All 80 round trips returned correct data.
PCIe does not set this rate.
The measured DDR target moves one 8-byte beat per clock-crossing round trip.
That costs about 27 cycles per beat into DDR and 54 out, at 250 MHz (INFERRED from the slope).
A useful video path needs a line- or burst-wide DDR path.
GoblinDMA, below, supersedes this path.

## GoblinDMA

GoblinDMA is our own Gen3 x8 DMA engine.
It replaces Intel's AVMM DMA and its descriptor controller.
The source is in the [GoblinDMA snapshot](../README.md).
Evidence: [GoblinDMA register](../evidence/2026-11-16-goblindma/findings.json).

The design has three clock domains.
The edge runs at 250 MHz and talks to the hard IP over Avalon-ST 256.
The engine runs at 200 MHz with one host-to-card and one card-to-host channel.
The register block runs at 125 MHz on BAR0 and BAR2.
Each channel reads descriptors from a host ring and writes completions back.
DDR access goes through a lease adapter.
The DDR memory service stays the only authority for page ownership.

Every build failed inside it at 250 MHz after our control logic moved off the failing paths.
The first GoblinDMA image met timing with setup +0.275 ns.
Use your own Avalon-ST DMA if you need margin at Gen3 x8.

### GoblinDMA throughput

CONFIRMED on this card, image `0CzORQ`, 2026-11-15.
Each run moved 16 MiB in one direction, with data compared.
Completions were polled; host buffers used 2 MiB huge pages.
Values are medians in MB/s:

| Descriptor size | Host to card | Card to host |
| --- | --- | --- |
| 4 KiB | 1,222 | 1,956 |
| 64 KiB | 2,615 | 3,482 |
| 256 KiB | 2,795 | 3,475 |
| 1 MiB | 2,825 | 3,468 |
| 16 MiB | 2,850 | 3,496 |

All 36 runs passed.
On the first image, each descriptor cost about 1.9 µs host to card and 1.2 µs card to host.
Use large descriptors, such as one per video frame.
On that image, 2 MiB huge pages changed nothing, so the IOMMU was not the limit.

Both directions at once is slow.
CONFIRMED on this card, 2026-11-16, 12 of 12 runs data-correct:

| Descriptor size | Card buffers | Each direction |
| --- | --- | --- |
| 4 KiB | different or same bank | 742 host to card, 823 card to host |
| 1 MiB | different banks | 1,003 to 1,097 |
| 1 MiB | same bank | 785 to 851 |

Nearly all the stall is at the DDR fast path.
CONFIRMED in the engine source: with both channels busy, the DDR arbiter alternates direction after every 64-byte line.
INFERRED from the generated DDR3 timing: each read-to-write turn costs about 4 AFI cycles, and each write-to-read turn about 6.
That averages 5 cycles per line instead of 1, a ceiling near 1.17 GB/s each way after refresh.
The measured large-descriptor rate, (card figure omitted) each way, sits 11% below that ceiling.
Turnaround is the leading explanation, not yet a confirmed sole cause; 4 KiB duplex is worse than it predicts.
Plan one direction at a time until GoblinDMA 2.5 is measured.

### GoblinDMA plan: v1.5 and 2.5

Since 2026-11-18 there is one plan: finish v1.5, then build 2.5 on it.
The earlier v2 design is superseded; no v2 RTL was written, fitted or run.
v2 rebuilt the datapath, but the duplex and 4 KiB stalls come from DDR turnarounds and descriptor fetch.
2.5 fixes those in the existing engine.
GoblinDMA stays application-agnostic so it can serve designs other than the AV1 encoder.

| Step | Work | Releases |
| --- | --- | --- |
| 1 | Reason counters for every stall, with no scheduling change | — |
| 2 | Descriptor and lease prefetch; a second, gated descriptor producer | — |
| 3 | Host lifecycle: reattach, per-session pages, function reset or its fallback | — |
| 4 | Card soak, recovery and fault injection | v1.5 |
| 5 | Direction batches, then buffered ready lines, then a bubble-free 512-bit payload path | — |
| 6 | Shared DDR scheduler with service guarantees for the encoder's clients | — |
| 7 | 2.5 acceptance tests | 2.5 |

v1.5 phases A and B are done and run on the card as image `0CzORQ`.
Steps 1 to 7 are not started; 2.5 exists as a proposal and a Python model.

2.5 replaces line-by-line alternation with bounded direction batches of up to 64 lines.
A waiting direction must be served within 256 service cycles.
Every issued read reserves its response slot before acceptance, so stalls apply backpressure and never drop data.
The scheduler must also work for same-bank buffers and fragmented pages.

INFERRED model, with 1.28 GB/s reserved for the encoder and other memory clients:

| Lines per batch | DMA each way (GB/s) |
| ---: | ---: |
| 4 | 2.21 |
| 16 | 3.88 |
| 64 | 4.66 |

The model is unmeasured.
Slower turns or row conflicts lower the 64-line result to (card figure omitted) each way.
The acceptance target is 4.0 GB/s each way beside at least 0.97 GB/s of encoder traffic.
If the card cannot sustain that, publish the measured envelope and keep a (card figure omitted) profile.

Use these design gates for new DMA logic:

- Two 200 MHz paths sit at +0.38 ns: the engine's seven-level tag table and a 34-column memory-service RAM path.
  New logic must not lengthen either; pipeline the first and shorten the second.
- Keep batching logic beside the DDR lease, next to the controller.
- Use only global clocks made by a PLL or the hard IP; never a register-divided clock.
- Register every M20K output before decision logic.
- Close timing by structure first; use seed sweeps last.

Evidence: [GoblinDMA plan findings](../evidence/2026-11-18-goblindma-plan/findings.json).

### GoblinDMA reset and faults

CONFIRMED on this card: 60 rounds of channel and engine resets under two-channel load pass.
Each run submitted 7,560 descriptors and accounted for every one, with no faults.
The earlier image failed this trial twice with a channel DDR watchdog fault.
The card-to-host drain ignored a DDR read that was offered but not yet accepted.
Count offered requests, not only accepted ones, before declaring a channel drained.
Engine bench phase 8i reproduces the fault without the fix.

GoblinDMA BAR2 `0x054` to `0x068` shows the DDR ECC controller registers.
CONFIRMED on this card: they match the JTAG reading of 2026-10-13.
DMA left the error counts unchanged.

Keep register access on any Gen3 BAR to single 32-bit loads and stores; see [PCIe](https://github.com/h4rm0n1c/x930613-board-reference/blob/main/manual/05-pcie.md).
Evidence: [Gen3 platform register](https://github.com/h4rm0n1c/x930613-board-reference/blob/main/evidence/2026-11-12-gen3-platform/findings.json).
The existing hardware register set does not provide a qualified descriptor ring.
Health-event MSI does not identify DMA completions.

CONFIRMED in generated source and Icarus: the translation entries can select distinct 64-bit host bases.
The Verilator table-readback test failed.
No high-IOVA hardware transfer is qualified.
The diagnostic first-1-MiB limit remains enforced for its exact profile.
Do not interpret the source result as permission to change live translation entries.
Stop admission and prove drain before any reviewed retargeting.
See the [October 26 evidence register](https://github.com/h4rm0n1c/x930613-board-reference/blob/main/evidence/2026-10-26/findings.json).

A DMA DONE flag can precede downstream delivery.
Wait for the engine and aggregate queues to drain.
Check payloads, guards, and the defined completion ordering.
Clearing BME or observing Transactions Pending clear alone does not prove all internal queues are empty.

If an operation fails after GO, keep the process, mappings, buffers, and root-port power ownership.
Do not kill the helper or unmap memory to simulate cancellation.
Do not reload the FPGA while an uncertain operation can still use a host address.
The production driver must define drain, quarantine, and bounded recovery.

## Completion contract

The DMA operation gate admits one descriptor at a time.
It reports DONE only after matching hard IP success, an idle DDR target and no DDR error.
A timeout before acceptance reports FAILED.
A timeout after acceptance reports UNCERTAIN.
Treat UNCERTAIN as owning host memory until recovery is proven.

A write status from the hard IP means the posted write left the FPGA.
It does not prove that host memory accepted it.

A one-entry completion mailbox holds each result until the host acknowledges its sequence.
New submissions wait for that acknowledgement.
A polling driver therefore cannot miss a completion.

CONFIRMED on the card on 2026-11-12 for owned transfers and unowned rejection; other gate paths remain simulation-only.
Our first Gen3 DMA image could not admit any DMA.
Its gate reset into quarantine, and the hardware tied the release input low.
Every simulation had tied that input high, so none showed the defect.
The fix releases the power-up quarantine once; a later fault quarantine still holds until reset.
Tie each simulation input to the value the hardware uses.
Evidence: [gate contract](https://github.com/h4rm0n1c/x930613-board-reference/blob/main/docs/DMA_OPERATION_GATE.md), [gate RTL](https://github.com/h4rm0n1c/x930613-board-reference/blob/main/hardware/platform/rtl/dma_operation_gate.sv).

BAR0 uses a 16-KiB combined aperture.
BAR2 places CRA at `0x0000`, DMA at `0x4000`, and inventory registers at `0x6000` through `0x6070`.
Inventory registers have 16-byte spacing.
A generated Avalon burst retains its initial agent.
Split diagnostic operations at agent boundaries.
Physical PCIe requests spanning register agents still need qualification.

Evidence: [transfer profile](https://github.com/h4rm0n1c/x930613-board-reference/blob/main/docs/DMA_TRANSPORT_PROFILE.md), [address translation](https://github.com/h4rm0n1c/x930613-board-reference/blob/main/docs/PCIE_HOST_ADDRESS_TRANSLATION.md), and [DDR transfer](https://github.com/h4rm0n1c/x930613-board-reference/blob/main/docs/DDR_ROUNDTRIP.md).

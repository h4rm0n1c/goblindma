# Lean PCIe DMA (replacing Intel's AVMM DMA)

Status (2026-11-14): **direction changed to a specialised engine**
([GOBLINDMA_SPEC](GOBLINDMA_SPEC.md)). verilog-pcie becomes a reference, not a
dependency. The general RX adapter below stays as test equipment and as the
reference model for the fixed-offset RX path.

## Why

Intel's Gen3 256-bit AVMM DMA (`altpcieav_256_app` + `dma_control`) is the
largest fixed block in the image and holds almost every remaining 250 MHz
setup failure (seed 5, 2026-11-13: 197 of the 200 worst paths; clock-split
seed 2, 2026-11-14: 16 of 21 failing paths, read mover to `write_desc_fifo`).
Goal: a thin 250 MHz
layer sits next to the HIP, and the DMA engine plus everything behind it run
on slower clocks.

## Plan

1. **Stratix V Avalon-ST adapter** to the generic TLP interface of
   verilog-pcie (MIT; docs/CORPUS.md "Lean PCIe DMA references"):
   - RX: `hardware/platform/rtl/pcie_sv_if_rx.sv` (done, below).
   - TX: the generic TLP to Avalon-ST, with the same pad rule, `tx_st_empty`
     in qwords, and flow control from `tx_cred_*` (Stratix V reports credit
     limits, not the Stratix 10 `cdts_consumed` pulses).
   - Config: decode `tl_cfg_add`/`tl_cfg_ctl` (4-bit index; RIFFA
     `altera.vh` lists devctl 0, lnkctl 2, command 3, MSI 0xD, bus/dev 0xF)
     into bus/device number, max payload, max read request, bus master enable.
2. **Engine:** verilog-pcie `dma_if_pcie` (read and write) with its TLP
   demux/mux, driven by a small descriptor block on BAR2 that replaces Intel's
   descriptor controller and the BAR2 mailbox ABI.
3. **HIP:** regenerate the Gen3 x8 HIP in Avalon-ST 256-bit mode
   (`altera_pcie_sv_hip_ast`, single packet per cycle), keeping the HIP X0
   placement, factory transceiver/EQ parameters and test_in 0xA8 that hold
   Gen3 x8 today.
4. **Measure:** fit size and 250 MHz slack against the Intel DMA image, then a
   volatile JTAG load (needs explicit approval) and the existing DMA tests.

## Stratix V RX framing (what the adapter relies on)

Sources: Quartus 25.1 vendor example `altpcied_ep_256bit_downstream.v`
(vendor source); RIFFA `rxr_engine_classic.v`/`rxc_engine_classic.v`
(community, agrees). Not yet observed on our card.

- One TLP starts per beat at most, at DW0, with multiple packets per cycle
  disabled.
- Payload is qword-aligned to its address. A blank DW follows a 3DW header
  when address bit 2 is 0, and follows a 4DW header when it is 1. For
  completions the address is the Lower Address field (also DW2 bit 2).
  Payload therefore starts at DW 3, 4 or 5.
- `rx_st_empty` counts empty qwords at eop. The adapter uses the header length
  instead, which is exact to the DW.
- `rx_st_ready` has a 3-cycle ready latency (vendor source: `readyLatency 3`
  in `altera_pcie_sv_hip_ast/pcie_sv_port.tcl`). The adapter's 16-beat skid
  FIFO assumes it.
- `rx_st_bar` is one-hot at sop.

## RX adapter verification

`scripts/sim-pcie-sv-if-rx.sh` (in `make check`): 600 random TLPs (3DW and
4DW writes, reads, completions, lengths 1 to 128, both pad cases) with the
exact 3-cycle ready latency and random output backpressure. Icarus and
Verilator both pass. A mutation that swaps the 3DW pad rule fails at the
first TLP.

Known limits: the skid FIFO is register-based (16 x 261 bits) and can move to
M20K. Messages with data take the address rule on DW3. There is no ECRC or
poisoned-TLP handling yet.

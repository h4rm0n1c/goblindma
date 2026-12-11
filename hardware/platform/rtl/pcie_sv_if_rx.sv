`default_nettype none
// Stratix V Hard IP for PCIe, Avalon-ST 256-bit RX -> generic TLP stream.
//
// Output follows the generic TLP interface of verilog-pcie (Alex Forencich,
// MIT; <corpus>/repos/verilog-pcie, rev 25156a9a): the header is
// presented separately (hdr[127:96] = DW0) and payload is DW-packed from
// data[31:0], with a per-DW strobe. This lets verilog-pcie's dma_if_pcie and
// TLP demux sit on the Stratix V HIP instead of Intel's AVMM DMA.
//
// Stratix V RX framing (vendor source: Quartus 25.1 altpcied_ep_256bit_
// downstream.v; RIFFA rxr/rxc_engine_classic.v agree):
//  - one TLP per beat at most, starting at DW0 (multiple_packets_per_cycle=0);
//  - payload is qword-aligned to its address: a blank DW follows a 3DW header
//    when address bit 2 is 0, and a 4DW header when address bit 2 is 1. For a
//    completion the "address" is the Lower Address field, also DW2[2];
//  - rx_st_empty counts empty qwords at eop (unused here: the payload length
//    comes from the header, which is exact to the DW);
//  - rx_st_ready has a 3-cycle ready latency. A skid FIFO absorbs it.
//  - rx_st_bar is one-hot per BAR, valid at sop.
//
// Messages with data (4DW, no address) are passed with the address rule
// applied to DW3; this adapter is not used for message payloads.
module pcie_sv_if_rx #(
    parameter integer FIFO_DEPTH = 16,
    parameter integer READY_LATENCY = 3
) (
    input  wire         clk,
    input  wire         rst,

    input  wire [255:0] rx_st_data,
    input  wire         rx_st_sop,
    input  wire         rx_st_eop,
    input  wire         rx_st_valid,
    input  wire [7:0]   rx_st_bar,
    output reg          rx_st_ready,

    output reg  [255:0] tlp_data,
    output reg  [7:0]   tlp_strb,
    output reg  [127:0] tlp_hdr,
    output reg  [2:0]   tlp_bar_id,
    output reg          tlp_valid,
    output reg          tlp_sop,
    output reg          tlp_eop,
    input  wire         tlp_ready
);
    localparam integer AW = $clog2(FIFO_DEPTH);
    initial if (FIFO_DEPTH < 2*(READY_LATENCY+2) || (1 << AW) != FIFO_DEPTH)
        $fatal(1, "pcie_sv_if_rx: FIFO_DEPTH must be a power of two >= 2*(READY_LATENCY+2)");

    // ---- skid FIFO (accepts every valid beat; ready leaves latency room) ----
    reg [260:0] fifo [0:FIFO_DEPTH-1]; // {bar[2:0], sop, eop, data}
    reg [AW:0] wr_ptr, rd_ptr;
    wire [AW:0] level = wr_ptr - rd_ptr;
    wire fifo_empty = level == 0;
    // One-hot BAR to index (BAR0..5; bit 6 = expansion ROM -> 6).
    wire [2:0] beat_bar =
        rx_st_bar[0] ? 3'd0 : rx_st_bar[1] ? 3'd1 : rx_st_bar[2] ? 3'd2 :
        rx_st_bar[3] ? 3'd3 : rx_st_bar[4] ? 3'd4 : rx_st_bar[5] ? 3'd5 :
        rx_st_bar[6] ? 3'd6 : 3'd0;
    always @(posedge clk) begin
        if (rx_st_valid) fifo[wr_ptr[AW-1:0]] <= {beat_bar, rx_st_sop, rx_st_eop, rx_st_data};
        if (rst) begin
            wr_ptr <= 0;
            rx_st_ready <= 1'b0;
        end else begin
            if (rx_st_valid) wr_ptr <= wr_ptr + 1'b1;
            // Beats still in flight after ready drops: READY_LATENCY, plus the
            // registered ready itself and the one being written now.
            rx_st_ready <= level <= (AW+1)'(FIFO_DEPTH - (READY_LATENCY + 3));
        end
    end
    wire [255:0] head_data = fifo[rd_ptr[AW-1:0]][255:0];
    wire head_eop = fifo[rd_ptr[AW-1:0]][256];
    wire head_sop = fifo[rd_ptr[AW-1:0]][257];
    wire [2:0] head_bar = fifo[rd_ptr[AW-1:0]][260:258];

    // ---- repacker ----
    reg have_prev;          // prev_data holds unsent payload of the current TLP
    reg first_pending;      // next output beat is the TLP's sop beat
    reg [255:0] prev_data;
    reg [2:0] offset;       // payload start DW in the sop beat (3, 4 or 5)
    reg [10:0] remaining;   // payload DWs not yet output
    reg [127:0] cur_hdr;
    reg [2:0] cur_bar;

    wire out_free = !tlp_valid || tlp_ready;
    // Start-of-TLP decode on the FIFO head.
    wire [31:0] h_dw0 = head_data[31:0];
    wire h_4dw = h_dw0[29];
    wire h_data = h_dw0[30];
    wire h_addr2 = h_4dw ? head_data[96+2] : head_data[64+2];
    wire [2:0] h_offset = h_4dw ? (h_addr2 ? 3'd5 : 3'd4) : (h_addr2 ? 3'd3 : 3'd4);
    wire [10:0] h_len = !h_data ? 11'd0 : (h_dw0[9:0] == 10'd0 ? 11'd1024 : {1'b0, h_dw0[9:0]});
    wire [127:0] h_hdr = {head_data[31:0], head_data[63:32], head_data[95:64],
                          h_4dw ? head_data[127:96] : 32'd0};

    function automatic [7:0] strb_for(input [10:0] dws);
        strb_for = dws >= 11'd8 ? 8'hff : 8'((9'd1 << dws[3:0]) - 1'b1);
    endfunction
    // Payload DWs left in prev_data (beat positions offset..7 of the window).
    wire [3:0] prev_room = 4'd8 - {1'b0, offset};
    wire flush_prev = have_prev && remaining <= {7'd0, prev_room};
    wire [511:0] window = {head_data, prev_data};

    always @(posedge clk) begin
        if (rst) begin
            rd_ptr <= 0;
            tlp_valid <= 1'b0;
            have_prev <= 1'b0;
            first_pending <= 1'b0;
        end else begin
            if (tlp_valid && tlp_ready) tlp_valid <= 1'b0;
            if (out_free) begin
                if (flush_prev) begin
                    // Remaining payload is entirely inside prev_data.
                    tlp_data <= 256'(prev_data >> (32*offset));
                    tlp_strb <= strb_for(remaining);
                    tlp_hdr <= cur_hdr; tlp_bar_id <= cur_bar;
                    tlp_sop <= first_pending; tlp_eop <= 1'b1; tlp_valid <= 1'b1;
                    have_prev <= 1'b0; first_pending <= 1'b0;
                end else if (have_prev && !fifo_empty) begin
                    tlp_data <= 256'(window >> (32*offset));
                    tlp_strb <= strb_for(remaining);
                    tlp_hdr <= cur_hdr; tlp_bar_id <= cur_bar;
                    tlp_sop <= first_pending; tlp_eop <= remaining <= 11'd8; tlp_valid <= 1'b1;
                    first_pending <= 1'b0;
                    remaining <= remaining <= 11'd8 ? 11'd0 : remaining - 11'd8;
                    prev_data <= head_data;
                    rd_ptr <= rd_ptr + 1'b1;
                    // Done once the window held the last DW; the consumed
                    // beat then carried only DWs below offset.
                    if (remaining <= 11'd8) have_prev <= 1'b0;
                end else if (!have_prev && !fifo_empty) begin
                    rd_ptr <= rd_ptr + 1'b1;
                    if (head_sop) begin
                        cur_hdr <= h_hdr; cur_bar <= head_bar; offset <= h_offset;
                        if (h_len <= 11'd8 - {8'd0, h_offset}) begin
                            // Header-only, or payload wholly in the sop beat.
                            tlp_data <= 256'(head_data >> (32*h_offset));
                            tlp_strb <= strb_for(h_len);
                            tlp_hdr <= h_hdr; tlp_bar_id <= head_bar;
                            tlp_sop <= 1'b1; tlp_eop <= 1'b1; tlp_valid <= 1'b1;
                        end else begin
                            prev_data <= head_data;
                            remaining <= h_len;
                            have_prev <= 1'b1; first_pending <= 1'b1;
                        end
                    end
                    // A non-sop beat with no TLP open is a framing error: drop.
                end
            end
        end
    end
endmodule

`default_nettype wire

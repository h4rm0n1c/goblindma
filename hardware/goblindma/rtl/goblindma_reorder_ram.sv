`default_nettype none
`timescale 1ns/1ps
// Reorder RAM of the video DMA: 512 rows of 32 B, {tag, row} addressed.
// Written by the edge RX (250 MHz), read by the engine (200 MHz). Simple
// dual-port M20K (7 blocks) with the output register plus one fabric register:
// rd_data is valid two read clocks after rd_en. There is no fabric path
// between the ports; the engine reads a row only after the completion event
// that covers it has crossed (events are pushed after the packet's last row).
module goblindma_reorder_ram #(
    parameter integer ADDR_BITS = 9
) (
    input  wire                 wr_clk,
    input  wire                 wr_en,
    input  wire [ADDR_BITS-1:0] wr_addr,
    input  wire [255:0]         wr_data,
    input  wire                 rd_clk,
    input  wire                 rd_en,
    input  wire [ADDR_BITS-1:0] rd_addr,
    output reg  [255:0]         rd_data
);
    (* ramstyle = "M20K, no_rw_check" *) reg [255:0] mem [0:(1<<ADDR_BITS)-1];
    reg [255:0] q1;

    always @(posedge wr_clk)
        if (wr_en) mem[wr_addr] <= wr_data;

    always @(posedge rd_clk) begin
        if (rd_en) q1 <= mem[rd_addr];
        rd_data <= q1;
    end
endmodule
`default_nettype wire

`default_nettype none
`timescale 1ns/1ps

// Single-clock first-word-fall-through FIFO with registered outputs.
// The storage has a registered read port so it maps to M20K or MLAB
// (RAM_STYLE). `count` includes entries already in the output stages and
// is a register, so it can drive an almost-full waitrequest directly.
// Capacity is DEPTH + 2 (the RAM plus the two read pipeline registers).
module sync_fifo #(
    parameter integer WIDTH = 8,
    parameter integer DEPTH_LOG2 = 4,
    parameter RAM_STYLE = "MLAB",
    parameter bit REGISTER_FULL = 1'b0
) (
    input  wire               clk,
    input  wire               reset_n,
    input  wire               wr_valid,
    output wire               wr_ready,
    input  wire [WIDTH-1:0]   wr_data,
    output reg                rd_valid,
    input  wire               rd_ready,
    output reg  [WIDTH-1:0]   rd_data,
    output reg  [DEPTH_LOG2+1:0] count
);
    localparam integer DEPTH = 1 << DEPTH_LOG2;
    (* ramstyle = RAM_STYLE *) reg [WIDTH-1:0] mem [0:DEPTH-1];
    reg [DEPTH_LOG2:0] wptr, rptr;
    reg [WIDTH-1:0] ram_q;
    reg ram_valid;
    wire ram_empty = wptr == rptr;
    wire ram_full = (wptr[DEPTH_LOG2] != rptr[DEPTH_LOG2]) &&
                    (wptr[DEPTH_LOG2-1:0] == rptr[DEPTH_LOG2-1:0]);
    reg full_q;
    wire full_now = REGISTER_FULL ? full_q : ram_full;
    assign wr_ready = !full_now;
    wire push = wr_valid && !full_now;
    wire move_out = ram_valid && (!rd_valid || rd_ready);
    wire fetch = !ram_empty && (!ram_valid || move_out);
    wire pop = rd_valid && rd_ready;
    wire [DEPTH_LOG2:0] wptr_next = wptr + {{DEPTH_LOG2{1'b0}}, push};
    wire [DEPTH_LOG2:0] rptr_next = rptr + {{DEPTH_LOG2{1'b0}}, fetch};

    always @(posedge clk) begin
        if (push) mem[wptr[DEPTH_LOG2-1:0]] <= wr_data;
        if (fetch) ram_q <= mem[rptr[DEPTH_LOG2-1:0]];
        if (move_out) rd_data <= ram_q;
    end
    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            wptr <= {(DEPTH_LOG2+1){1'b0}};
            rptr <= {(DEPTH_LOG2+1){1'b0}};
            ram_valid <= 1'b0;
            rd_valid <= 1'b0;
            count <= {(DEPTH_LOG2+2){1'b0}};
            full_q <= 1'b0;
        end else begin
            full_q <= (wptr_next[DEPTH_LOG2] != rptr_next[DEPTH_LOG2]) &&
                      (wptr_next[DEPTH_LOG2-1:0] == rptr_next[DEPTH_LOG2-1:0]);
            if (push) wptr <= wptr + 1'b1;
            if (fetch) begin
                rptr <= rptr + 1'b1;
                ram_valid <= 1'b1;
            end else if (move_out) begin
                ram_valid <= 1'b0;
            end
            if (move_out) rd_valid <= 1'b1;
            else if (rd_ready) rd_valid <= 1'b0;
            count <= count + {{(DEPTH_LOG2+1){1'b0}}, push} - {{(DEPTH_LOG2+1){1'b0}}, pop};
        end
    end
endmodule

`default_nettype wire

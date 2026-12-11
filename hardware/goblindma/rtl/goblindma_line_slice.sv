`timescale 1ns/1ps
`default_nettype none

// GoblinDMA copy of hardware/platform/rtl/ddr_line_stage.sv (identical
// behaviour) so every build and bench that globs goblindma/rtl has it.
// Two register entries give a single forward stage and cut the ready path.
// out_data comes straight from a register (no read mux on the output): the
// output can drive a wide, high-fanout consumer directly; a 512-bit read
// mux on the output is a deep, high-fanout path. The second entry is a
// skid register filled while the output is held. A synchronous clear
// discards both entries. Payload is invalid when empty.
module goblindma_line_slice #(
    parameter integer WIDTH = 1
) (
    input  wire             clk,
    input  wire             reset_n,
    input  wire             clear,
    input  wire             in_valid,
    output wire             in_ready,
    input  wire [WIDTH-1:0] in_data,
    output wire             out_valid,
    input  wire             out_ready,
    output wire [WIDTH-1:0] out_data
);
    reg out_full, skid_full;
    reg [WIDTH-1:0] out_q, skid_q;
    wire push = in_valid && in_ready;
    wire load = !out_full || out_ready;

    assign in_ready = !skid_full;
    assign out_valid = out_full;
    assign out_data = out_q;

    always @(posedge clk) begin
        if (load) out_q <= skid_full ? skid_q : in_data;
        if (!skid_full) skid_q <= in_data;
    end

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            out_full <= 1'b0; skid_full <= 1'b0;
        end else if (clear) begin
            out_full <= 1'b0; skid_full <= 1'b0;
        end else if (load) begin
            out_full <= skid_full || push;
            skid_full <= 1'b0;
        end else if (push) begin
            skid_full <= 1'b1;
        end
    end
endmodule
`default_nettype wire

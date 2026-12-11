`default_nettype none
`timescale 1ns/1ps
// 32-entry per-tag table with one write port and three asynchronous reads,
// kept in registers and multiplexers.
//
// goblindma_engine reads t_rows at the channels' free_tag registers. When
// the table was a plain array, (* ramstyle = "logic" *) on it was honoured and
// then undone: Quartus 25.1's Auto RAM Replacement re-inferred it from the
// register logic as altsyncram t_rows_rtl_0..2 (Warning 276020), folded the
// channels' free_tag registers into the M20K address registers, and made the
// channel's tag selection the critical path (fits E1rJdO, gTaqFC +0.37 ns,
// kRGuPu -0.161 ns). Auto RAM Replacement is an entity setting, so this
// module turns it off for itself only.
(* altera_attribute = "-name AUTO_RAM_RECOGNITION OFF" *)
module goblindma_tag_table #(
    parameter integer WIDTH = 5
) (
    input  wire             clk,
    input  wire             we,
    input  wire [4:0]       waddr,
    input  wire [WIDTH-1:0] wdata,
    input  wire [4:0]       ra0,
    output wire [WIDTH-1:0] rd0,
    input  wire [4:0]       ra1,
    output wire [WIDTH-1:0] rd1,
    input  wire [4:0]       ra2,
    output wire [WIDTH-1:0] rd2
);
    (* ramstyle = "logic" *) reg [WIDTH-1:0] t [0:31];
    always @(posedge clk)
        if (we) t[waddr] <= wdata;
    assign rd0 = t[ra0];
    assign rd1 = t[ra1];
    assign rd2 = t[ra2];
endmodule
`default_nettype wire

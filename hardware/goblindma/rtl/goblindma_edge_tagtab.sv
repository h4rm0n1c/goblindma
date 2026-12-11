`default_nettype none
`timescale 1ns/1ps
// Tag table of the video DMA edge (250 MHz).
//
// request_rows: rows of 32 B requested per tag, written when the MRd is
// granted on TX, read by RX to place completions (first_row = rows -
// ByteCount/32, docs/GOBLINDMA_REVIEW.md F7). armed: set on grant; cleared by
// the final or failed completion (done), by a kill from the engine
// (quarantine, F4) and by reset.
//
// Lookup: lookup_tag is a register in the RX pipeline (R1); lookup_rows and
// lookup_armed are registered here and line up with R2. A done for the tag
// being looked up in the same cycle is forwarded, so the read never returns a
// stale armed bit for a disarm already issued.
module goblindma_edge_tagtab #(
    parameter integer TAGS_LOG2 = 5
) (
    input  wire                 clk,
    input  wire                 rst_n,
    input  wire                 issue_valid,
    input  wire [TAGS_LOG2-1:0] issue_tag,
    input  wire [4:0]           issue_rows,
    input  wire [TAGS_LOG2-1:0] lookup_tag,
    output reg  [4:0]           lookup_rows,
    output reg                  lookup_armed,
    input  wire                 done_valid,
    input  wire [TAGS_LOG2-1:0] done_tag,
    input  wire                 kill_valid,
    input  wire [TAGS_LOG2-1:0] kill_tag,
    output reg                  any_armed
);
    localparam integer TAGS = 1 << TAGS_LOG2;
    (* ramstyle = "MLAB, no_rw_check" *) reg [4:0] rows_mem [0:TAGS-1];
    reg [TAGS-1:0] armed;

    always @(posedge clk) begin
        if (issue_valid) rows_mem[issue_tag] <= issue_rows;
        lookup_rows <= rows_mem[lookup_tag];
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            armed <= {TAGS{1'b0}};
            lookup_armed <= 1'b0;
            any_armed <= 1'b0;
        end else begin
            armed <= (armed
                      & ~({{(TAGS-1){1'b0}}, done_valid} << done_tag)
                      & ~({{(TAGS-1){1'b0}}, kill_valid} << kill_tag))
                     | ({{(TAGS-1){1'b0}}, issue_valid} << issue_tag);
            lookup_armed <= armed[lookup_tag]
                            && !(done_valid && done_tag == lookup_tag)
                            && !(kill_valid && kill_tag == lookup_tag);
            any_armed <= |armed;
        end
    end
endmodule
`default_nettype wire

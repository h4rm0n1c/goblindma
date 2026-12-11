`default_nettype none
`timescale 1ns/1ps
// Phase C C3: BAR2-driven test producer and sink for the sequencer input
// (200 MHz). docs/GOBLINDMA_PHASE_C_DESIGN.md section 10 ("a small
// BAR2-driven test producer, off by default").
//
// Selected by POLICY[20] (sel); goblindma_top then routes both channels'
// sequencer ports here instead of to the external producer port.
// Producer: the control block mirrors one descriptor, its identity, grant
// number, channel and a go counter. Each change of the go counter (by one,
// as written at 125 MHz) offers that descriptor once on the chosen channel;
// the offer stays until the port takes it, or is cancelled by a reset of
// that channel or the engine, or by sel going low. taken counts offers the
// port took; cancelled counts the others.
// Sink: always ready. Per channel it counts records and keeps the last one
// (bytes, status, identity).
module goblindma_seq_tp (
    input  wire          clk,
    input  wire          rst_n,
    input  wire          sel,
    input  wire [1:0]    ch_reset,
    input  wire          eng_reset,
    input  wire [7:0]    go,
    input  wire          tp_ch,
    input  wire [159:0]  tp_desc,
    input  wire [105:0]  tp_id,
    input  wire [1:0]    tp_grant,
    output reg  [1:0]    of_valid,
    input  wire [1:0]    of_ready,
    output wire [319:0]  of_desc,
    output wire [211:0]  of_id,
    output wire [3:0]    of_grant,
    input  wire [1:0]    sk_valid,
    output wire [1:0]    sk_ready,
    input  wire [271:0]  sk_rec,
    // {cancelled[7:0], taken[7:0]}, then per channel {count[15:0], last record[135:0]}
    output reg  [15:0]   tp_counts,
    output reg  [303:0]  sink_view
);
    reg [7:0] go_seen;
    reg [159:0] d;
    reg [105:0] id;
    reg [1:0] g;
    assign of_desc = {d, d};
    assign of_id = {id, id};
    assign of_grant = {g, g};
    assign sk_ready = {sel, sel};

    integer c;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            go_seen <= 8'd0; of_valid <= 2'b00; tp_counts <= 16'd0; sink_view <= 304'd0;
        end else begin
            for (c = 0; c < 2; c = c + 1) begin
                if (of_valid[c] && of_ready[c]) begin
                    of_valid[c] <= 1'b0;
                    tp_counts[7:0] <= tp_counts[7:0] + 8'd1;
                end else if (of_valid[c] && (!sel || ch_reset[c] || eng_reset)) begin
                    of_valid[c] <= 1'b0;
                    tp_counts[15:8] <= tp_counts[15:8] + 8'd1;
                end
                if (sk_valid[c] && sel) begin
                    sink_view[152*c +: 16] <= sink_view[152*c +: 16] + 16'd1;
                    sink_view[152*c + 16 +: 136] <= sk_rec[136*c +: 136];
                end
            end
            // a new offer once the previous one is gone
            if (go != go_seen && of_valid == 2'b00 && sel) begin
                go_seen <= go_seen + 8'd1;
                d <= tp_desc; id <= tp_id; g <= tp_grant;
                of_valid[tp_ch] <= 1'b1;
            end else if (!sel) begin
                go_seen <= go;
            end
        end
    end
endmodule
`default_nettype wire

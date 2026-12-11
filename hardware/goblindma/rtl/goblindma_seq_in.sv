`default_nettype none
`timescale 1ns/1ps
// Phase C C3: the second descriptor input of one GoblinDMA channel (200 MHz).
// docs/GOBLINDMA_PHASE_C_DESIGN.md section 5.
//
// A card-side producer (the "sequencer") offers descriptors on a ready/valid
// port, each with an identity {source, context, epoch, job, sequence} and the
// number of the grant it claims. Every offer the port takes gets exactly one
// record on the sink, in this order of cases:
//   - refused here (status 7) when the grant is not valid, the context or
//     epoch differs, the descriptor breaks the host descriptor rules, or the
//     host or card range is not wholly inside the grant (widened ends). A
//     refused descriptor never reaches the channel; reason and count are kept.
//   - accepted: it waits in a one-entry slot until the channel takes it, and
//     its record comes from the channel when it retires (status and bytes as
//     a CQ entry would carry them), or
//   - aborted (status 6, bytes 0) when a channel reset finds it accepted and
//     not retired (flush), whether it was in the slot or in flight.
// Records are returned in retirement order; a refusal can overtake accepted
// descriptors still in flight.
// Sink space is reserved when the port takes an offer: the port is ready only
// while (identities in flight + records queued + offers being checked) stays
// below DEPTH, so neither the channel's retirement nor a reset ever waits for
// the sink. Sink backpressure only stops the port.
// Grants are configuration (changed only while the channel is disabled and
// idle), held in RAM in goblindma_ctrl: this block presents the claimed
// grant number on g_addr and reads the grant two cycles later on g_q. Each is
// {valid, context[7:0], epoch[31:0], host base page [51:0], host end page
// [51:0] (exclusive), card base page [19:0], card end page [20:0]
// (exclusive)}; pages are 4 KiB.
// One offer is checked at a time, registered as offered (no logic between
// the port and the register): 1 range ends, 2 grant read, 3 checks,
// 4 decision. The port takes at most one offer every five cycles.
module goblindma_seq_in #(
    parameter integer DEPTH_LOG2 = 3
) (
    input  wire          clk,
    input  wire          rst_n,
    input  wire          seq_en,            // POLICY: sequencer input on for this channel
    output wire [1:0]    g_addr,            // grant read (goblindma_ctrl), two-cycle latency
    input  wire [185:0]  g_q,
    input  wire          ch_open,           // the channel can take new work
    input  wire          flush,             // channel reset in progress: abort everything
    output wire          flush_done,
    output wire          busy,              // something accepted is not retired, or an offer is in check
    // offer
    input  wire          of_valid,
    output wire          of_ready,
    input  wire [159:0]  of_desc,           // {cookie, flags, len, card[31:0], host}
    input  wire [105:0]  of_id,             // {source[1:0], context, epoch, job, sequence}
    input  wire [1:0]    of_grant,
    // slot (to the channel)
    output reg           sl_valid,
    output wire [255:0]  sl_desc,           // host descriptor layout
    input  wire          sl_take,
    // retirement (from the channel)
    input  wire          rc_valid,
    input  wire [2:0]    rc_status,
    input  wire [26:0]   rc_bytes,
    // sink
    output wire          sk_valid,
    input  wire          sk_ready,
    output wire [135:0]  sk_rec,            // {id, status, bytes}
    // statistics
    output reg  [15:0]   n_refused,
    output reg  [2:0]    last_reason        // 1 grant, 2 context/epoch, 3 format, 4 host range, 5 card range
);
    localparam integer DEPTH = 1 << DEPTH_LOG2;
    localparam [2:0] ST_ABORT = 3'd6, ST_REFUSED = 3'd7;
    localparam [2:0] R_GRANT = 3'd1, R_ID = 3'd2, R_FORMAT = 3'd3, R_HOST = 3'd4, R_CARD = 3'd5;

    // ------------------------------------------------------------ the offer in check
    reg [2:0] st;                       // 0 empty, 1 ends, 2 grant read, 3 checks, 4 decision
    reg st_empty, st_dec;
    reg [159:0] o_desc;
    reg [105:0] o_id;
    reg [1:0] o_grant;
    reg [64:0] o_hend;
    reg [32:0] o_cend;
    reg f_gv, f_idok, f_fok, f_hok, f_cok, pass_q;
    assign g_addr = o_grant;

    // ------------------------------------------------------------ identity FIFO (accepted, not retired)
    wire id_push, id_pop, id_valid;
    wire [105:0] id_head;
    wire [DEPTH_LOG2+1:0] id_count;
    sync_fifo #(.WIDTH(106), .DEPTH_LOG2(DEPTH_LOG2), .RAM_STYLE("MLAB")) idf (
        .clk(clk), .reset_n(rst_n), .wr_valid(id_push), .wr_ready(), .wr_data(o_id),
        .rd_valid(id_valid), .rd_ready(id_pop), .rd_data(id_head), .count(id_count));

    // ------------------------------------------------------------ sink FIFO
    wire sk_push;
    reg [135:0] sk_in;
    wire [DEPTH_LOG2+1:0] sk_count;
    sync_fifo #(.WIDTH(136), .DEPTH_LOG2(DEPTH_LOG2), .RAM_STYLE("MLAB")) skf (
        .clk(clk), .reset_n(rst_n), .wr_valid(sk_push), .wr_ready(), .wr_data(sk_in),
        .rd_valid(sk_valid), .rd_ready(sk_ready), .rd_data(sk_rec), .count(sk_count));

    // Sink space is reserved at take: identities + records + the offer in check.
    wire [DEPTH_LOG2+2:0] reserved = {1'b0, id_count} + {1'b0, sk_count} + {{(DEPTH_LOG2+2){1'b0}}, st != 3'd0};
    assign of_ready = seq_en && ch_open && !flush && st_empty && reserved < (DEPTH_LOG2+3)'(DEPTH);
    wire take = of_valid && of_ready;

    // grant fields (g_q, valid in state 3)
    wire        cg_valid = g_q[185];
    wire [7:0]  cg_ctx   = g_q[184:177];
    wire [31:0] cg_epoch = g_q[176:145];
    wire [51:0] cg_hbase = g_q[144:93];
    wire [51:0] cg_hend  = g_q[92:41];
    wire [19:0] cg_cbase = g_q[40:21];
    wire [20:0] cg_cend  = g_q[20:0];
    wire [63:0] c_host = o_desc[63:0];
    wire [31:0] c_card = o_desc[95:64];
    wire [31:0] c_len = o_desc[127:96];
    wire [15:0] c_flags = o_desc[143:128];
    // the host descriptor rules (as goblindma_channel's CHECK), card below 4 GiB by width
    wire c_fok = c_host[11:0] == 12'd0 && c_card[11:0] == 12'd0 && c_len != 32'd0 && c_len[7:0] == 8'd0
                 && (c_len[31:26] == 6'd0 || c_len == 32'h0400_0000) && c_flags[15:1] == 15'd0
                 && !o_hend[64] && !(o_cend[32] && o_cend[31:0] != 32'd0);

    // decision in state 4
    wire dec = st_dec;
    wire pass = pass_q;
    wire [2:0] reason = !f_gv ? R_GRANT : !f_idok ? R_ID : !f_fok ? R_FORMAT : !f_hok ? R_HOST : R_CARD;
    // sink writes, one per cycle: retirement, then the flush, then a decision
    wire flush_pop = flush && !rc_valid && id_valid;
    wire dec_sink = dec && (!pass || flush);           // refusal, or an abort during a flush
    wire dec_slot = dec && pass && !flush;
    // a refusal needs the sink write port; an abort of the offer in check
    // follows every older accepted identity (records stay in order)
    wire dec_go = dec_sink ? !rc_valid && !flush_pop && (!pass || id_count == '0)
                : dec_slot ? !sl_valid : 1'b0;
    assign id_push = dec_slot && dec_go;
    assign id_pop = rc_valid || flush_pop;
    assign sk_push = rc_valid || flush_pop || (dec_sink && dec_go);
    always @(*) begin
        if (rc_valid) sk_in = {id_head, rc_status, rc_bytes};
        else if (flush_pop) sk_in = {id_head, ST_ABORT, 27'd0};
        else sk_in = {o_id, pass ? ST_ABORT : ST_REFUSED, 27'd0};
    end

    assign busy = id_count != '0 || st != 3'd0;
    assign flush_done = id_count == '0 && st == 3'd0 && !sl_valid;

    // slot: the host descriptor layout {64'd0, reserved, cookie, flags, len, card, host}
    reg [159:0] sl_d;
    assign sl_desc = {64'd0, sl_d[159:144], sl_d[143:128], sl_d[127:96], 32'd0, sl_d[95:64], sl_d[63:0]};

    always @(posedge clk) begin
        if (take) begin
            o_desc <= of_desc; o_id <= of_id; o_grant <= of_grant;
        end
        if (st == 3'd1) begin
            o_hend <= {1'b0, c_host} + {33'd0, c_len};
            o_cend <= {1'b0, c_card} + {1'b0, c_len};
        end
        if (st == 3'd3) begin
            f_gv <= cg_valid;
            f_idok <= o_id[103:96] == cg_ctx && o_id[95:64] == cg_epoch;
            f_fok <= c_fok;
            f_hok <= c_host[63:12] >= cg_hbase && o_hend <= {1'b0, cg_hend, 12'd0};
            f_cok <= c_card[31:12] >= cg_cbase && o_cend <= {cg_cend, 12'd0};
            pass_q <= cg_valid && o_id[103:96] == cg_ctx && o_id[95:64] == cg_epoch && c_fok &&
                      c_host[63:12] >= cg_hbase && o_hend <= {1'b0, cg_hend, 12'd0} &&
                      c_card[31:12] >= cg_cbase && o_cend <= {cg_cend, 12'd0};
        end
        if (id_push) sl_d <= o_desc;
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= 3'd0; st_empty <= 1'b1; st_dec <= 1'b0; sl_valid <= 1'b0;
            n_refused <= 16'd0; last_reason <= 3'd0;
        end else begin
            st_empty <= (st == 3'd0 && !take) || (dec && dec_go);
            st_dec <= st == 3'd3 || (dec && !dec_go);
            if (take) st <= 3'd1;
            else if (st != 3'd0 && st != 3'd4) st <= st + 3'd1;
            else if (dec && dec_go) st <= 3'd0;
            if (dec && dec_go && !pass) begin
                n_refused <= n_refused + 16'd1;
                last_reason <= reason;
            end
            if (flush || sl_take) sl_valid <= 1'b0;
            if (id_push) sl_valid <= 1'b1;
        end
    end

    // synthesis translate_off
    /* verilator lint_off SYNCASYNCNET */
    always @(posedge clk) if (rst_n) begin
        if (rc_valid && !id_valid) $display("%m: ERROR retirement record with no accepted descriptor");
        if ({27'd0, sk_count} > DEPTH) $display("%m: ERROR sink overflow");
        if (sl_take && !sl_valid) $display("%m: ERROR slot taken while empty");
    end
    /* verilator lint_on SYNCASYNCNET */
    // synthesis translate_on
endmodule
`default_nettype wire

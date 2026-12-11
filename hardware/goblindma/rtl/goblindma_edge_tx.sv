`default_nettype none
`timescale 1ns/1ps
// TX side of the video DMA edge (250 MHz, HIP clock); docs/GOBLINDMA_REVIEW.md
// 2.5. One packet at a time on the 256-bit tx_st stream.
//
// Sources, in priority order:
//   cp  register-read completions, ready-made beats from the 125 MHz domain
//   wr  posted writes (C2H data and CQ entries in one stream, F8)
//   rd  read requests (H2C data and descriptor fetches)
// cp first; wr and rd alternate. wr and rd need Bus Master Enable; the mask
// applies at packet boundaries only.
//
// PCIe ordering (v1.5): a completion must not pass a posted write. When a
// completion reaches the head (in S_IDLE, so it is a new packet) it records
// how many posted headers are waiting in this domain (wh_written minus the
// headers granted, at least 1 if one is visible), and counts that down on
// each wr grant; it is granted at zero. Each wr packet is fully emitted
// before the next grant, so a register read issued after the engine posted
// a write returns after it. Later posted headers do not delay it. With Bus
// Master Enable off the wait is skipped: queued writes cannot be sent, and a
// completion must not wait for them.
//
// Store and forward: a packet is granted only when all its beats (cp) or rows
// (wr) have crossed into this domain, counted from the FIFOs' read-side
// written counts minus what this former has already granted. The engine's
// push order therefore does not matter for safety.
//
// Posted write of k rows, payload at DW4 (rows are 32 B aligned, so a 3DW
// header has the pad and a 4DW header has none):
//   beat 0      {row0[127:0], header}
//   beat i      {row_i[127:0], row_(i-1)[255:128]}
//   beat k      {zeros, row_(k-1)[255:128]}        eop, empty 2
// A CQ entry (half) is the single beat {row[127:0], header}, eop, empty 0.
// A read request is the single beat {zeros, header}, eop, empty 2.
//
// readyLatency 3: ready is registered twice; the second copy (adv) enables
// every beat, so a beat registered while adv is high is on tx_st three cycles
// after the ready it answers.
//
// MSI: after the eop of a posted packet marked msi, the vector becomes
// pending; app_msi_req is raised one cycle after that eop beat and held
// until app_msi_ack (F9). MSI needs MSI enable and Bus Master Enable. While
// MSI is disabled no vector stays pending (v1.5, review I4).
// Platform event MSI (ev_msi, one cycle, 2.5): its own pending bit, set only
// while MSI and BME are on, cleared when either goes off, served after the
// channel vectors and not part of idle, so an event arriving while the host
// has stopped can never hold back a reset acknowledgement. The host reads
// the event queue once after enabling, so a dropped request loses nothing.
//
// posted_sent counts posted packets (data rows and CQ entries) in tx_st
// order. The engine compares it with the packets it handed over to decide
// that a reset channel's writes are all ahead of any later register-read
// completion (v1.5 reset acknowledgement, review C1/C2).
//
// Simple version: one idle cycle to grant, then a settle time after each
// packet so every registered head/availability value reflects the pops.
module goblindma_edge_tx #(
    parameter integer CP_LOG2 = 3,       // completion beat FIFO depth (log2)
    parameter integer WD_LOG2 = 9,       // posted row FIFO depth (log2)
    parameter integer MSI_VECTORS = 4
) (
    input  wire          clk,
    input  wire          rst_n,
    output reg  [255:0]  tx_st_data,
    output reg           tx_st_sop,
    output reg           tx_st_eop,
    output reg           tx_st_valid,
    output reg  [1:0]    tx_st_empty,
    input  wire          tx_st_ready,
    // completion beats
    input  wire          cp_valid,
    output wire          cp_pop,
    input  wire [255:0]  cp_beat,
    input  wire          cp_sop,
    input  wire          cp_eop,
    input  wire [1:0]    cp_empty,
    input  wire [1:0]    cp_nbeats,      // on the sop beat: beats in the packet (1..3)
    input  wire [CP_LOG2:0] cp_written,
    // read requests
    input  wire          rd_valid,
    output wire          rd_pop,
    input  wire [61:0]   rd_addr,
    input  wire          rd_is64,
    input  wire [4:0]    rd_tag,
    input  wire [4:0]    rd_rows,        // 1..16
    // posted headers
    input  wire          wh_valid,
    output wire          wh_pop,
    input  wire [61:0]   wh_addr,
    input  wire          wh_is64,
    input  wire          wh_half,
    input  wire          wh_msi,
    input  wire [4:0]    wh_rows,        // 1..16, ignored for half
    input  wire [4:0]    wh_msi_num,
    input  wire [5:0]    wh_written,     // headers ever written (mod 64), read-side view
    // posted rows
    input  wire          wd_valid,
    output wire          wd_pop,
    input  wire [255:0]  wd_row,
    input  wire [WD_LOG2:0] wd_written,
    // configuration
    input  wire [15:0]   requester_id,
    input  wire          bme,
    input  wire          msi_enable,
    input  wire          ev_msi,           // platform event MSI request (one cycle)
    input  wire [4:0]    ev_msi_num,
    // tag table
    output reg           issue_valid,
    output reg  [4:0]    issue_tag,
    output reg  [4:0]    issue_rows,
    // MSI
    output reg           app_msi_req,
    input  wire          app_msi_ack,
    output reg  [4:0]    app_msi_num,
    output reg           idle,
    output reg           underrun,      // a granted packet found its FIFO empty (must never happen)
    output reg  [15:0]   posted_sent    // posted packets whose eop beat has been committed to tx_st
);
    localparam [1:0] S_IDLE = 2'd0, S_CP = 2'd1, S_WR = 2'd2, S_RD = 2'd3;

    // ---------------------------------------------------- ready latency
    reg ready_r1, ready_r2;
    always @(posedge clk or negedge rst_n)
        if (!rst_n) begin ready_r1 <= 1'b0; ready_r2 <= 1'b0; end
        else begin ready_r1 <= tx_st_ready; ready_r2 <= ready_r1; end
    wire adv = ready_r2;

    // ------------------------------------------ T1: headers and availability
    reg [127:0] hdr_wr, hdr_rd;
    reg [CP_LOG2:0] cp_taken, cp_avail;
    reg [WD_LOG2:0] wd_taken, wd_avail;
    reg cp_ok, wr_ok, rd_ok;
    reg cp_armed;
    reg [5:0] cp_wait, wh_taken;                       // posted headers still ahead of the head completion
    wire [5:0] wh_seen = wh_written - wh_taken;
    wire [5:0] wh_pending = (wh_seen == 6'd0 && wh_valid) ? 6'd1 : wh_seen;
    // With Bus Master Enable off posted writes cannot leave, and completions
    // must still be served: they go first (the host has stopped the writes).
    wire cp_clear = cp_wait == 6'd0 || !bme;
    wire [9:0] wr_len = wh_half ? 10'd4 : {2'b00, wh_rows, 3'b000};
    wire [31:0] wh_lo = {wh_addr[29:0], 2'b00};
    wire [31:0] rd_lo = {rd_addr[29:0], 2'b00};
    always @(posedge clk) begin
        hdr_wr <= {wh_is64 ? wh_lo : 32'd0,
                   wh_is64 ? wh_addr[61:30] : wh_lo,
                   requester_id, 8'h00, 4'hf, 4'hf,
                   2'b01, wh_is64, 5'b00000, 14'h0000, wr_len};
        hdr_rd <= {rd_is64 ? rd_lo : 32'd0,
                   rd_is64 ? rd_addr[61:30] : rd_lo,
                   requester_id, 3'b000, rd_tag, 4'hf, 4'hf,
                   2'b00, rd_is64, 5'b00000, 14'h0000, 2'b00, rd_rows, 3'b000};
        cp_avail <= cp_written - cp_taken;
        wd_avail <= wd_written - wd_taken;
        cp_ok <= cp_valid && cp_sop && cp_avail >= {{(CP_LOG2-1){1'b0}}, cp_nbeats} && cp_armed && cp_clear;
        wr_ok <= wh_valid && bme
                 && wd_avail >= (wh_half ? {{WD_LOG2{1'b0}}, 1'b1} : {{(WD_LOG2-4){1'b0}}, wh_rows});
        rd_ok <= rd_valid && bme;
    end

    // ------------------------------------------------------- T2: the FSM
    reg [1:0] state;
    reg [1:0] settle;
    reg prefer_rd;
    reg [127:0] hdr_q;
    reg [4:0] beat_i, rows_q;
    reg half_q, msi_q;
    reg [4:0] msi_num_q;
    reg [127:0] hold;
    reg [MSI_VECTORS-1:0] msi_pend;
    reg evt_pend;
    reg [4:0] evt_num_q;

    wire grant_cp = state == S_IDLE && settle == 2'd0 && cp_ok;
    wire grant_wr = state == S_IDLE && settle == 2'd0 && !cp_ok && wr_ok && (!rd_ok || !prefer_rd);
    wire grant_rd = state == S_IDLE && settle == 2'd0 && !cp_ok && rd_ok && (!wr_ok || prefer_rd);

    // Pops: one per emitted beat of a cp packet; one per row of a wr packet;
    // headers and read records at grant.
    wire wr_row_beat = state == S_WR && (half_q || beat_i < rows_q);
    assign cp_pop = adv && state == S_CP && cp_valid;
    assign wd_pop = adv && wr_row_beat && wd_valid;
    assign wh_pop = grant_wr;
    assign rd_pop = grant_rd;

    wire wr_last = state == S_WR && (half_q || beat_i == rows_q);
    wire emit = adv && (state == S_CP ? cp_valid : state == S_WR ? (!wr_row_beat || wd_valid) : state == S_RD);
    wire pkt_end = emit && (state == S_CP ? cp_eop : state == S_WR ? wr_last : state == S_RD);

    always @(posedge clk) begin
        if (grant_wr) begin
            hdr_q <= hdr_wr;
            rows_q <= wh_rows;
            half_q <= wh_half;
            msi_q <= wh_msi;
            msi_num_q <= wh_msi_num;
        end else if (grant_rd) begin
            hdr_q <= hdr_rd;
        end
        if (grant_wr || grant_rd || grant_cp) beat_i <= 5'd0;
        else if (emit) beat_i <= beat_i + 5'd1;
        if (wd_pop) hold <= wd_row[255:128];

        // T3: output beat
        if (state == S_CP) begin
            tx_st_data <= cp_beat;
            tx_st_sop <= cp_sop;
            tx_st_eop <= cp_eop;
            tx_st_empty <= cp_empty;
        end else if (state == S_WR) begin
            tx_st_data[127:0] <= beat_i == 5'd0 ? hdr_q : hold;
            tx_st_data[255:128] <= wr_row_beat ? wd_row[127:0] : 128'd0;
            tx_st_sop <= beat_i == 5'd0;
            tx_st_eop <= wr_last;
            tx_st_empty <= half_q ? 2'd0 : 2'd2;
        end else begin
            tx_st_data <= {128'd0, hdr_q};
            tx_st_sop <= 1'b1;
            tx_st_eop <= 1'b1;
            tx_st_empty <= 2'd2;
        end
        issue_tag <= rd_tag;
        issue_rows <= rd_rows;
    end

    integer v;
    reg msi_pick_valid;
    reg [4:0] msi_pick;
    always @(*) begin
        msi_pick_valid = 1'b0;
        msi_pick = 5'd0;
        for (v = MSI_VECTORS - 1; v >= 0; v = v - 1)
            if (msi_pend[v]) begin msi_pick_valid = 1'b1; msi_pick = v[4:0]; end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
            settle <= 2'd3;
            prefer_rd <= 1'b0;
            tx_st_valid <= 1'b0;
            cp_taken <= {(CP_LOG2+1){1'b0}};
            wd_taken <= {(WD_LOG2+1){1'b0}};
            issue_valid <= 1'b0;
            msi_pend <= {MSI_VECTORS{1'b0}};
            evt_pend <= 1'b0; evt_num_q <= 5'd0;
            app_msi_req <= 1'b0;
            app_msi_num <= 5'd0;
            idle <= 1'b0;
            underrun <= 1'b0;
            posted_sent <= 16'd0;
            cp_armed <= 1'b0; cp_wait <= 6'd0; wh_taken <= 6'd0;
        end else begin
            if (grant_wr) wh_taken <= wh_taken + 6'd1;
            if (grant_cp) cp_armed <= 1'b0;
            else if (!cp_armed && state == S_IDLE && cp_valid && cp_sop) begin
                cp_armed <= 1'b1;
                cp_wait <= (grant_wr && wh_pending != 6'd0) ? wh_pending - 6'd1 : wh_pending;
            end else if (grant_wr && cp_wait != 6'd0) cp_wait <= cp_wait - 6'd1;
            if (pkt_end && state == S_WR) posted_sent <= posted_sent + 16'd1;
            tx_st_valid <= emit;
            issue_valid <= grant_rd;
            if (grant_cp) begin
                state <= S_CP;
                cp_taken <= cp_taken + {{(CP_LOG2-1){1'b0}}, cp_nbeats};
            end else if (grant_wr) begin
                state <= S_WR;
                prefer_rd <= 1'b1;
                wd_taken <= wd_taken + (wh_half ? {{WD_LOG2{1'b0}}, 1'b1} : {{(WD_LOG2-4){1'b0}}, wh_rows});
            end else if (grant_rd) begin
                state <= S_RD;
                prefer_rd <= 1'b0;
            end else if (pkt_end) begin
                state <= S_IDLE;
            end
            if (state != S_IDLE) settle <= 2'd3;
            else if (settle != 2'd0) settle <= settle - 2'd1;
            if (adv && ((state == S_CP && !cp_valid) || (wr_row_beat && !wd_valid))) underrun <= 1'b1;

            // MSI after the eop of a marked posted packet.
            if (app_msi_req && app_msi_ack) app_msi_req <= 1'b0;
            else if (!app_msi_req && (msi_pick_valid || evt_pend) && msi_enable && bme) begin
                app_msi_req <= 1'b1;
                app_msi_num <= msi_pick_valid ? msi_pick : evt_num_q;
            end
            if (!msi_enable || !bme) evt_pend <= 1'b0;
            else if (ev_msi) begin evt_pend <= 1'b1; evt_num_q <= ev_msi_num; end
            else if (!app_msi_req && !msi_pick_valid && evt_pend) evt_pend <= 1'b0;
            // With MSI disabled nothing is pending: the host polls, and a
            // vector left pending would hold idle low forever (review I4).
            msi_pend <= msi_enable
                        ? ((msi_pend
                            & ~((!app_msi_req && msi_pick_valid && bme)
                                ? ({{(MSI_VECTORS-1){1'b0}}, 1'b1} << msi_pick) : {MSI_VECTORS{1'b0}}))
                           | ((pkt_end && state == S_WR && msi_q)
                              ? ({{(MSI_VECTORS-1){1'b0}}, 1'b1} << msi_num_q) : {MSI_VECTORS{1'b0}}))
                        : {MSI_VECTORS{1'b0}};
            idle <= state == S_IDLE && !cp_valid && !rd_valid && !wh_valid && !wd_valid
                    && !app_msi_req && msi_pend == {MSI_VECTORS{1'b0}};
        end
    end
endmodule
`default_nettype wire

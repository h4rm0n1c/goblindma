`default_nettype none
`timescale 1ns/1ps
// RX side of the video DMA edge (250 MHz, HIP clock). Feed-forward, never
// stalls; docs/GOBLINDMA_REVIEW.md 2.3.
//
//   R0  HIP outputs registered, no logic
//   R1  header field selection and type decode (sop beat only)
//   R2  tag table read (goblindma_edge_tagtab), completion field checks
//   R3  per-packet context: accept, first_row, rows, last, error
//   R4  reorder RAM write, completion event, request record, counters
//
// Completions (for the engine's reads) are written into the reorder RAM at
// {tag, first_row + n}. first_row = request_rows(tag) - ByteCount/32 (F7).
// The payload of every accepted completion starts at a fixed DW (DW4 with the
// pad, DW3 without; CPL_PAD_DW3), so a 32 B row is fixed wiring of two beats:
// no shifter. A completion is accepted only if its tag is armed, status is
// Successful, it is not poisoned, Lower Address[4:0] = 0, length is 8 to 128
// DW in whole rows, Byte Count[4:0] = 0 and the rows fit the request (F6).
// Anything else for an armed tag is dropped, reported in the event as an
// error and disarms the tag. A completion for a disarmed tag is dropped and
// counted (late, F4).
//
// One event per completion is pushed at its eop beat, in the same cycle as
// its last row write, so the engine never sees an event before its rows are
// in the RAM, and an rx_st_err on any beat still marks the event.
// (The review pushes at the header; changed here, see docs/GOBLINDMA_EDGE.md.)
//
// Requests to BAR0/BAR2 are pushed as one record at the sop beat. Write data
// is the first DW only (DW3, DW4 or DW5 by header size and address bit 2);
// the control domain executes only single-DW writes. rq_len is the length for
// 1 to 16 DW and 0 for anything longer (the control domain answers such reads
// with Completer Abort).
//
// The data ranks R0..R3 keep AUTO_SHIFT_REGISTER_RECOGNITION off: Quartus
// otherwise packs them into a RAM shift register (seen in the first fit),
// which removes the placement freedom the ranks exist for.
//
// rx_st_ready drops when either output FIFO has fewer than READY_MARGIN free
// entries: with readyLatency 3, the ready register, the free-count register
// and R0..R3 in flight, at most 9 more beats can still arrive.
module goblindma_edge_rx #(
    parameter bit     CPL_PAD_DW3 = 1'b1,
    parameter integer RQ_ADDR_BITS = 16,
    parameter integer READY_MARGIN = 12,
    parameter integer RQ_W = 2 + (RQ_ADDR_BITS - 2) + 5 + 8 + 32 + 29
) (
    input  wire           clk,
    input  wire           rst_n,
    input  wire [255:0]   rx_st_data,
    input  wire           rx_st_sop,
    input  wire           rx_st_eop,
    input  wire           rx_st_valid,
    input  wire           rx_st_err,
    input  wire [7:0]     rx_st_bar,
    output reg            rx_st_ready,
    output reg            rx_st_mask,
    output reg  [4:0]     lookup_tag,
    input  wire [4:0]     lookup_rows,
    input  wire           lookup_armed,
    output reg            done_valid,
    output reg  [4:0]     done_tag,
    output reg            ram_we,
    output reg  [8:0]     ram_addr,
    output reg  [255:0]   ram_data,
    output reg            ev_push,
    output reg  [17:0]    ev_record,   // {tag, first_row[3:0], rows, last, error[2:0]}
    input  wire           ev_ready,
    input  wire [6:0]     ev_free,
    output reg            rq_push,
    output reg  [RQ_W-1:0] rq_record,  // {bar2, write, addr[RQ_ADDR_BITS-1:2], len, first_be, last_be, wdata, ctx}
    input  wire           rq_ready,
    input  wire [5:0]     rq_free,
    output reg  [7:0]     count_strobes // late, malformed, dropped request, unknown type,
                                        // poisoned, event overflow, request overflow, rx_st_err
);
    localparam [2:0] E_OK = 3'd0, E_UR = 3'd1, E_CA = 3'd2, E_POISON = 3'd3, E_MALFORMED = 3'd4;

    // ------------------------------------------------------------------ R0
    (* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [255:0] d0;
    reg v0, sop0, eop0, err0;
    reg [7:0] bar0;
    always @(posedge clk) begin
        d0 <= rx_st_data;
        sop0 <= rx_st_sop;
        eop0 <= rx_st_eop;
        err0 <= rx_st_err;
        bar0 <= rx_st_bar;
    end
    always @(posedge clk or negedge rst_n)
        if (!rst_n) v0 <= 1'b0; else v0 <= rx_st_valid;

    // ------------------------------------------------------------------ R1
    wire [31:0] h0 = d0[31:0], h1 = d0[63:32], h2 = d0[95:64], h3 = d0[127:96];
    (* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [255:0] d1;
    reg v1, sop1, eop1, err1;
    reg t1_cpl, t1_data, t1_mem, t1_ep, t1_tag_hi_ok, t1_bar0, t1_bar2;
    reg [9:0] t1_len;
    reg [2:0] t1_status, t1_tc;
    reg [1:0] t1_attr;
    reg [11:0] t1_bc;
    reg [6:0] t1_la;
    reg [15:0] t1_reqid;
    reg [7:0] t1_reqtag;
    reg [3:0] t1_fbe, t1_lbe;
    reg [RQ_ADDR_BITS-1:2] t1_addr;
    reg t1_wsel3, t1_wsel5;
    always @(posedge clk) begin
        d1 <= d0; sop1 <= sop0; eop1 <= eop0; err1 <= err0;
        if (v0 && sop0) begin
            t1_cpl <= h0[28:24] == 5'b01010 && h0[31] == 1'b0 && h0[29] == 1'b0;
            t1_mem <= h0[28:24] == 5'b00000 && h0[31] == 1'b0;
            t1_data <= h0[30];
            t1_len <= h0[9:0];
            t1_ep <= h0[14];
            t1_tc <= h0[22:20];
            t1_attr <= h0[13:12];
            t1_status <= h1[15:13];
            t1_bc <= h1[11:0];
            t1_tag_hi_ok <= h2[15:13] == 3'b000;
            lookup_tag <= h2[12:8];
            t1_la <= h2[6:0];
            t1_reqid <= h1[31:16];
            t1_reqtag <= h1[15:8];
            t1_lbe <= h1[7:4];
            t1_fbe <= h1[3:0];
            t1_addr <= h0[29] ? h3[RQ_ADDR_BITS-1:2] : h2[RQ_ADDR_BITS-1:2];
            t1_wsel3 <= !h0[29] && h2[2];   // 3DW, addr[2]=1: data at DW3
            t1_wsel5 <= h0[29] && h3[2];    // 4DW, addr[2]=1: data at DW5
            t1_bar0 <= bar0[0];
            t1_bar2 <= bar0[2];
        end
    end
    always @(posedge clk or negedge rst_n)
        if (!rst_n) v1 <= 1'b0; else v1 <= v0;

    // ------------------------------------------------------------------ R2
    (* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [255:0] d2;
    reg v2, sop2, eop2, err2;
    reg t2_cpl, t2_cpld, t2_req, t2_unknown, t2_write, t2_bar2, t2_ep, t2_tag_hi_ok;
    reg t2_len_ok, t2_la_ok, t2_bc_ok;
    reg [2:0] t2_status;
    reg [4:0] t2_rows, t2_bc_rows, t2_rq_len, t2_tag;
    reg [31:0] t2_wdata;
    reg [RQ_ADDR_BITS-1:2] t2_addr;
    reg [3:0] t2_fbe, t2_lbe;
    reg [28:0] t2_ctx;
    always @(posedge clk) begin
        d2 <= d1; sop2 <= sop1; eop2 <= eop1; err2 <= err1;
        if (v1 && sop1) begin
            t2_cpl <= t1_cpl;
            t2_cpld <= t1_cpl && t1_data;
            t2_req <= t1_mem && (t1_bar0 || t1_bar2) && !err1;
            t2_unknown <= !t1_cpl && !t1_mem;
            t2_write <= t1_data;
            t2_bar2 <= t1_bar2;
            t2_ep <= t1_ep;
            t2_tag_hi_ok <= t1_tag_hi_ok;
            t2_tag <= lookup_tag;
            t2_status <= t1_status;
            // Whole rows of 32 B, 8 to 128 DW (length 0 means 1024: rejected).
            t2_len_ok <= t1_len[2:0] == 3'b000 && t1_len[9:8] == 2'b00 && t1_len[7:3] != 5'd0;
            t2_rows <= t1_len[7:3];
            t2_la_ok <= t1_la[4:0] == 5'd0;
            // Byte Count 32 to 512 in whole rows (0 means 4096: rejected).
            t2_bc_ok <= t1_bc[4:0] == 5'd0 && t1_bc[11:10] == 2'b00 && t1_bc[9:5] != 5'd0;
            t2_bc_rows <= t1_bc[9:5];
            t2_rq_len <= (t1_len[9:4] == 6'd0 && t1_len[3:0] != 4'd0) ? {1'b0, t1_len[3:0]}
                       : (t1_len == 10'd16) ? 5'd16 : 5'd0;
            t2_wdata <= t1_wsel3 ? d1[127:96] : t1_wsel5 ? d1[191:160] : d1[159:128];
            t2_addr <= t1_addr;
            t2_fbe <= t1_fbe;
            t2_lbe <= t1_lbe;
            t2_ctx <= {t1_reqid, t1_reqtag, t1_tc, t1_attr};
        end
    end
    always @(posedge clk or negedge rst_n)
        if (!rst_n) v2 <= 1'b0; else v2 <= v1;

    // ------------------------------------------------------------------ R3
    (* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [255:0] d3;
    reg v3, sop3, eop3, err3;
    reg c_cpl, c_armed, c_accept, c_last, c_req, c_unknown, c_poison_drop, c_beat_err;
    reg [4:0] c_tag, c_rows;
    reg [3:0] c_first_row;
    reg [2:0] c_error;
    reg [RQ_W-1:0] c_rq;

    // Disarm of an earlier packet still in R3 (eop) or R4 (done register):
    // forwarded so a duplicate after the final completion is not accepted.
    wire r3_disarm = v3 && eop3 && c_cpl && c_armed && (c_last || c_beat_err || err3);
    wire armed_eff = lookup_armed && t2_tag_hi_ok
                     && !(r3_disarm && c_tag == t2_tag)
                     && !(done_valid && done_tag == t2_tag);
    wire [5:0] first_row_wide = {1'b0, lookup_rows} - {1'b0, t2_bc_rows};
    wire fits = !first_row_wide[5] && t2_rows <= t2_bc_rows;
    wire status_ok = t2_status == 3'b000;
    reg [2:0] error_now;
    always @(*) begin
        if (!status_ok)
            error_now = t2_status == 3'b001 ? E_UR : t2_status == 3'b100 ? E_CA : E_MALFORMED;
        else if (t2_ep)
            error_now = E_POISON;
        else if (!t2_cpld || !t2_len_ok || !t2_la_ok || !t2_bc_ok || !fits)
            error_now = E_MALFORMED;
        else
            error_now = E_OK;
    end

    always @(posedge clk) begin
        d3 <= d2; sop3 <= sop2; eop3 <= eop2; err3 <= err2;
        if (v2 && sop2) begin
            c_cpl <= t2_cpl;
            c_armed <= t2_cpl && armed_eff;
            c_tag <= t2_tag;
            c_error <= error_now;
            c_accept <= t2_cpl && armed_eff && error_now == E_OK;
            c_last <= error_now != E_OK || t2_rows == t2_bc_rows;
            c_rows <= error_now == E_OK ? t2_rows : 5'd0;
            c_first_row <= first_row_wide[3:0];
            c_req <= t2_req && !(t2_write && t2_ep);
            c_poison_drop <= t2_req && t2_write && t2_ep;
            c_unknown <= t2_unknown;
            c_rq <= {t2_bar2, t2_write, t2_addr, t2_rq_len, t2_fbe, t2_lbe, t2_wdata, t2_ctx};
        end
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            v3 <= 1'b0;
            c_beat_err <= 1'b0;
        end else begin
            v3 <= v2;
            if (v2 && sop2) c_beat_err <= err2;
            else if (v2) c_beat_err <= c_beat_err || err2;
        end
    end

    // ------------------------------------------------------------------ R4
    reg [3:0] row_ptr;
    // A row is the rest of the previous beat plus the start of this one:
    // payload at DW4 -> {beat[127:0], prev[255:128]}; at DW3 -> {beat[95:0], prev[255:96]}.
    wire [255:0] row_now;
    generate
        if (CPL_PAD_DW3) begin : g_pad
            reg [127:0] half;
            always @(posedge clk) if (v3) half <= d3[255:128];
            assign row_now = {d3[127:0], half};
        end else begin : g_nopad
            reg [159:0] half;
            always @(posedge clk) if (v3) half <= d3[255:96];
            assign row_now = {d3[95:0], half};
        end
    endgenerate
    wire pkt_err = c_beat_err || err3;   // any beat of the packet, including this one
    wire [2:0] ev_error = (pkt_err && c_error == E_OK) ? E_MALFORMED : c_error;
    wire ev_now = v3 && eop3 && c_cpl && c_armed;
    wire rq_now = v3 && sop3 && c_req;

    always @(posedge clk) begin
        if (v3 && sop3) row_ptr <= c_first_row;
        else if (v3) row_ptr <= row_ptr + 4'd1;
        ram_addr <= {c_tag, row_ptr};
        ram_data <= row_now;
        ev_record <= {c_tag, c_first_row, c_rows, c_last || pkt_err, ev_error};
        done_tag <= c_tag;
        rq_record <= c_rq;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ram_we <= 1'b0;
            ev_push <= 1'b0;
            done_valid <= 1'b0;
            rq_push <= 1'b0;
            count_strobes <= 8'd0;
            rx_st_ready <= 1'b0;
            rx_st_mask <= 1'b1;
        end else begin
            ram_we <= v3 && !sop3 && c_accept;
            ev_push <= ev_now && ev_ready;
            done_valid <= ev_now && (c_last || pkt_err);
            rq_push <= rq_now && rq_ready;
            count_strobes <= {
                v0 && err0,                               // 7 rx_st_err beat
                rq_now && !rq_ready,                      // 6 request overflow
                ev_now && !ev_ready,                      // 5 event overflow
                v3 && sop3 && c_poison_drop,              // 4 poisoned write dropped
                v3 && sop3 && c_unknown,                  // 3 unknown type
                v3 && sop3 && !c_cpl && !c_unknown && !c_req && !c_poison_drop, // 2 request dropped
                ev_now && ev_error == E_MALFORMED,        // 1 malformed completion
                v3 && eop3 && c_cpl && !c_armed           // 0 late or unexpected completion
            };
            rx_st_ready <= rq_free >= 6'(READY_MARGIN) && ev_free >= 7'(READY_MARGIN);
            rx_st_mask <= rq_free <= 6'd28;
        end
    end
endmodule
`default_nettype wire

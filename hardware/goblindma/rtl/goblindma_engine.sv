`default_nettype none
`timescale 1ns/1ps
// Video DMA engine (200 MHz): two channels (0: H2C, 1: C2H) and the shared
// resources between them and the edge. docs/GOBLINDMA_ENGINE.md.
//
// Tag pool (32 tags = reorder RAM slots):
//  - a read is admitted only while the outstanding completion space fits the
//    HIP's buffer: CplH counts the 64 B segments a read can return (RCB 64),
//    CplD counts 16 B units, both against the mirrored ko_cpl_spc values (F3);
//  - every event is checked: the tag must be waiting, first_row must equal
//    the rows already received (F7), last must agree with the request size;
//  - a waiting tag older than TIMEOUT_TICKS is timed out (F4);
//  - an error, a progress mismatch or a timeout quarantines the tag: it is
//    never reissued until reset, the edge is told to disarm it (kill), and the
//    owning channel is told the tag is gone with the status (2 or 3);
//  - quarantined tags keep their admission reservation (late completions may
//    still occupy the HIP buffer), except after a UR or CA completion: that
//    completion ends the request, so nothing more can arrive for it;
//  - a channel whose read can never be admitted (no tag outstanding that is
//    not quarantined, and no free tag or not enough completion space) is
//    told so (starved) and fails its descriptor with status 5 instead of
//    waiting forever; recovery is an engine reset.
// Time only advances while Bus Master Enable is set, so a host that turns
// off bus mastering does not time out the reads it stalled.
//
// v1.5 (docs/GOBLINDMA_CTRL.md, "v1.5 register and reset contract"):
//  - quarantine survives every local reset: only rst_n (a link-level reset)
//    clears it, because a timed-out read's completion may still arrive;
//  - a read ended by a UR or CA completion is not quarantined: the channel
//    gets it back as gone (status 2) with gone_final and frees it, which
//    releases its reservation;
//  - eng_reset (level) resets both channels on its 0->1 edge; eng_gen counts
//    once both have and the engine is quiescent (no live tag, posted stream
//    and edge idle, no kill pending). rst_n is no longer used for that;
//  - DDR line-port statistics for the stall investigation.
//
// Arbiters: reads (round robin, one grant every other cycle so registered
// admission state is never stale), reorder RAM reads (round robin, data to
// the requester 3 cycles after the grant), the posted stream (one whole
// packet at a time: rows, then header; F8) and the DDR line port (channel 0
// writes, channel 1 reads).
//
// Line-port arbitration is in goblindma_line_arbiter: H2C writes, C2H reads,
// and a mixed read/write role. POLICY controls weighted batches or per-line
// round robin. The role select is registered before the wide write-data mux.
// Independent owner queues steer ordered reads/reports without changing the
// channels' accounting. Role flush discards only role work; DMA keeps running.
// arb_stats retains the eight 2.5 counters; role_stats adds accepted lines and
// wait cycles. docs/GOBLINDMA_CTRL.md defines weights, bounds and counters.
//
// Phase C sequencer input (C3): one goblindma_seq_in per channel between the
// sq_* offer / sk_* sink ports and the channel. seq_en and the grants are
// configuration (changed only while the channel is disabled and idle); the
// grants live in RAM in goblindma_ctrl, read by address (seq_gaddr, per
// channel) with the grant on seq_gq two cycles later.
// seq_stats per channel (32 bits): [15:0] refused offers, [18:16] last
// refusal reason, [19] the last stop was a sequencer descriptor's error.
module goblindma_engine #(
    parameter integer TICK_LOG2 = 10,          // time unit 2^10 x 5 ns = 5.12 us
    parameter integer TIMEOUT_TICKS = 9766     // ~50 ms
) (
    input  wire          clk,
    input  wire          rst_n,
    // ---- per-channel configuration and doorbells (index 0 H2C, 1 C2H)
    input  wire [1:0]    ch_enable,
    input  wire [1:0]    ch_reset,
    input  wire          eng_reset,
    input  wire [127:0]  ch_sq_base,
    input  wire [7:0]    ch_sq_log2,
    input  wire [127:0]  ch_cq_base,
    input  wire [7:0]    ch_cq_log2,
    input  wire [1:0]    ch_msi_en,
    input  wire [9:0]    ch_msi_vec,
    input  wire [31:0]   ch_sq_tail,
    input  wire [31:0]   ch_cq_head,
    output wire [1:0]    ch_idle,
    output wire [5:0]    ch_err_code,
    output wire [31:0]   ch_err_cookie,
    output wire [31:0]   ch_sq_head,
    output wire [31:0]   ch_cq_tail,
    output reg  [5:0]    tags_quarantined,
    output reg  [15:0]   stray_events,
    output wire          engine_idle,
    output reg  [3:0]    eng_gen,
    output wire [7:0]    ch_reset_gen,
    output wire [49:0]   ch_fault,
    output reg  [95:0]   ddr_stats,          // {active cycles, stall cycles, lines}
    input wire [7:0] role_batch,
    input wire [7:0] c2h_batch,
    output wire [63:0] role_stats,
    input  wire [18:0]   pol_cfg,            // {prefetch[1:0], idle_limit, batch_lines, batch_en}
    output reg  [255:0]  arb_stats,
    output wire [191:0]  pf_stats,           // per channel {stop_rec, q_count, issue, fetch}
    // Phase C sequencer input, per channel
    input  wire [1:0]    seq_en,
    output wire [3:0]    seq_gaddr,          // per channel grant number to read
    input  wire [371:0]  seq_gq,             // per channel 186-bit grant (goblindma_seq_in)
    input  wire [1:0]    sq_valid,
    output wire [1:0]    sq_ready,
    input  wire [319:0]  sq_desc,            // per channel {cookie, flags, len, card[31:0], host}
    input  wire [211:0]  sq_id,              // per channel {source, context, epoch, job, sequence}
    input  wire [3:0]    sq_grant,
    output wire [1:0]    sk_valid,
    input  wire [1:0]    sk_ready,
    output wire [271:0]  sk_rec,             // per channel {id, status, bytes[26:0]}
    output wire [63:0]   seq_stats,
    // ---- edge, 200 MHz side
    output wire          rd_valid,
    input  wire          rd_ready,
    output wire [61:0]   rd_addr,
    output wire          rd_is64,
    output wire [4:0]    rd_tag,
    output wire [4:0]    rd_rows,
    output wire          wd_valid,
    input  wire          wd_ready,
    output wire [255:0]  wd_row,
    output wire          wh_valid,
    input  wire          wh_ready,
    output wire [61:0]   wh_addr,
    output wire          wh_is64,
    output wire [4:0]    wh_rows,
    output wire          wh_half,
    output wire          wh_msi,
    output wire [4:0]    wh_msi_num,
    input  wire          ev_valid,
    output wire          ev_ready,
    input  wire [4:0]    ev_tag,
    input  wire [3:0]    ev_first_row,
    input  wire [4:0]    ev_rows,
    input  wire          ev_last,
    input  wire [2:0]    ev_error,
    output reg           rr_en,
    output reg  [8:0]    rr_addr,
    input  wire [255:0]  rr_data,
    output wire          kill_valid,
    input  wire          kill_ready,
    output wire [4:0]    kill_tag,
    input  wire          edge_idle,
    input  wire [15:0]   posted_sent,      // posted packets the edge has put on tx_st (mirror)
    input  wire [2:0]    cfg_mps,
    input  wire [2:0]    cfg_mrrs,
    input  wire          cfg_bme,
    input  wire [7:0]    cpl_spc_header,
    input  wire [11:0]   cpl_spc_data,
    // ---- DDR line port (64 B lines)
    output wire ln_role,
    input wire ln_role_refused,
    input wire role_valid, role_write, role_flush,
    output wire role_ready, role_draining, role_stall,
    input wire [25:0] role_addr,
    input wire [511:0] role_wdata,
    input wire [63:0] role_be,
    output wire role_rvalid,
    input wire role_rready,
    output wire [511:0] role_rdata,
    output wire [3:0] role_rerr,
    output wire role_wdone, role_werr,
    output wire [15:0] role_lookups, role_refusals,
    output wire          ln_valid,
    input  wire          ln_ready,
    output wire          ln_write,
    output wire [25:0]   ln_addr,
    output wire [511:0]  ln_wdata,
    output wire [63:0]   ln_be,
    input  wire          ln_rvalid,
    output wire          ln_rready,
    input  wire [511:0]  ln_rdata,
    input  wire [3:0]    ln_rerr,
    input  wire          ln_wdone,
    input  wire          ln_werr
);
    // Request sizes from the negotiated values (F14).
    wire [4:0] read_rows = cfg_mrrs == 3'd0 ? 5'd4 : cfg_mrrs == 3'd1 ? 5'd8 : 5'd16;
    wire [4:0] packet_rows = cfg_mps == 3'd0 ? 5'd4 : 5'd8;

    // ------------------------------------------------------------ channels
    wire [1:0] rq_valid, rq_grant, done_valid, gone_valid, free_valid;
    wire [1:0] starved;
    wire [1:0] rr_req, rr_gnt, rr_dvalid, pp_valid, pp_grant, pp_half, pp_msi;
    wire [1:0] pr_valid, pr_pop, cl_valid, cl_ready, cl_write, cl_rready;
    wire [63:0] rq_addr [0:1];
    wire [4:0] rq_rows [0:1];
    wire [4:0] free_tag [0:1];
    wire [8:0] ch_rr_addr [0:1];
    wire [63:0] pp_addr [0:1];
    wire [4:0] pp_rows [0:1];
    wire [4:0] pp_msi_num [0:1];
    wire [127:0] pp_cq [0:1];
    wire [255:0] pr_row [0:1];
    wire [25:0] cl_addr [0:1];
    wire [511:0] cl_wdata [0:1];
    wire [5:0] owned [0:1];
    wire [1:0] ch_resetting, ch_active, post_wait, ch_quiet, posted_done;
    reg [4:0] done_tag_q, gone_tag_q;
    reg [2:0] gone_code_q;
    reg gone_final_q;
    reg [TICK_LOG2-1:0] ftick;
    reg ftick_p;                    // free-running watchdog tick
    reg [1:0] done_valid_q, gone_valid_q;
    wire [4:0] grant_tag;
    wire [1:0] seq_open, seq_flush, seq_flushed, seq_busy, sl_valid, sl_take, rc_valid, stop_src;
    wire [255:0] sl_desc [0:1];
    wire [2:0] rc_status [0:1];
    wire [26:0] rc_bytes [0:1];

    genvar c;
    generate
        for (c = 0; c < 2; c = c + 1) begin : g_ch
            goblindma_seq_in sin (
                .clk(clk), .rst_n(rst_n),
                .seq_en(seq_en[c]), .g_addr(seq_gaddr[2*c +: 2]), .g_q(seq_gq[186*c +: 186]),
                .ch_open(seq_open[c]), .flush(seq_flush[c]), .flush_done(seq_flushed[c]), .busy(seq_busy[c]),
                .of_valid(sq_valid[c]), .of_ready(sq_ready[c]), .of_desc(sq_desc[160*c +: 160]),
                .of_id(sq_id[106*c +: 106]), .of_grant(sq_grant[2*c +: 2]),
                .sl_valid(sl_valid[c]), .sl_desc(sl_desc[c]), .sl_take(sl_take[c]),
                .rc_valid(rc_valid[c]), .rc_status(rc_status[c]), .rc_bytes(rc_bytes[c]),
                .sk_valid(sk_valid[c]), .sk_ready(sk_ready[c]), .sk_rec(sk_rec[136*c +: 136]),
                .n_refused(seq_stats[32*c +: 16]), .last_reason(seq_stats[32*c + 16 +: 3]));
            assign seq_stats[32*c + 19] = stop_src[c];
            assign seq_stats[32*c + 20 +: 12] = 12'd0;
            goblindma_channel #(.C2H(c == 1)) ch (
                .clk(clk), .rst_n(rst_n),
                .enable(ch_enable[c]), .reset_req(ch_reset[c]),
                .eng_req(eng_reset), .tick(ftick_p), .bme(cfg_bme), .post_wait(post_wait[c]),
                .reset_gen(ch_reset_gen[4*c +: 4]), .fault(ch_fault[25*c +: 25]),
                .resetting(ch_resetting[c]), .active(ch_active[c]),
                .quiet(ch_quiet[c]), .posted_done(posted_done[c]),
                .sq_base(ch_sq_base[64*c +: 64]), .sq_log2(ch_sq_log2[4*c +: 4]),
                .cq_base(ch_cq_base[64*c +: 64]), .cq_log2(ch_cq_log2[4*c +: 4]),
                .msi_en(ch_msi_en[c]), .msi_vec(ch_msi_vec[5*c +: 5]),
                .sq_tail(ch_sq_tail[16*c +: 16]), .cq_head(ch_cq_head[16*c +: 16]),
                .read_rows(read_rows), .packet_rows(packet_rows),
                .pf_en(pol_cfg[17 + c]), .fetch_idx(pf_stats[96*c +: 16]),
                .issue_idx(pf_stats[96*c + 16 +: 16]), .q_count(pf_stats[96*c + 32 +: 4]),
                .stop_rec(pf_stats[96*c + 36 +: 60]), .stop_src(stop_src[c]),
                .seq_open(seq_open[c]), .seq_flush(seq_flush[c]), .seq_flushed(seq_flushed[c]),
                .seq_busy(seq_busy[c]), .sl_valid(sl_valid[c]), .sl_desc(sl_desc[c]), .sl_take(sl_take[c]),
                .rc_valid(rc_valid[c]), .rc_status(rc_status[c]), .rc_bytes(rc_bytes[c]),
                .idle(ch_idle[c]), .err_code(ch_err_code[3*c +: 3]),
                .err_cookie(ch_err_cookie[16*c +: 16]), .sq_head(ch_sq_head[16*c +: 16]),
                .cq_tail(ch_cq_tail[16*c +: 16]), .owned(owned[c]),
                .rq_valid(rq_valid[c]), .rq_grant(rq_grant[c]), .rq_addr(rq_addr[c]),
                .rq_rows(rq_rows[c]), .rq_tag(grant_tag),
                .done_valid(done_valid_q[c]), .done_tag(done_tag_q),
                .gone_valid(gone_valid_q[c]), .gone_tag(gone_tag_q), .gone_code(gone_code_q),
                .gone_final(gone_final_q),
                .free_valid(free_valid[c]), .free_tag(free_tag[c]), .starved(starved[c]),
                .rr_req(rr_req[c]), .rr_gnt(rr_gnt[c]), .rr_addr(ch_rr_addr[c]),
                .rr_dvalid(rr_dvalid[c]), .rr_data(rr_data),
                .pp_valid(pp_valid[c]), .pp_grant(pp_grant[c]), .pp_addr(pp_addr[c]),
                .pp_rows(pp_rows[c]), .pp_half(pp_half[c]), .pp_msi(pp_msi[c]),
                .pp_msi_num(pp_msi_num[c]), .pp_cq(pp_cq[c]),
                .pr_valid(pr_valid[c]), .pr_pop(pr_pop[c]), .pr_row(pr_row[c]),
                .ln_valid(cl_valid[c]), .ln_ready(cl_ready[c]), .ln_write(cl_write[c]),
                .ln_addr(cl_addr[c]), .ln_wdata(cl_wdata[c]),
                .ln_rvalid(c == 1 ? dma_rvalid : 1'b0), .ln_rready(cl_rready[c]),
                .ln_rdata(ln_rdata), .ln_rerr(ln_rerr),
                .ln_wdone(c == 0 ? dma_wdone : 1'b0), .ln_werr(c == 0 ? dma_werr : 1'b0));
        end
    endgenerate

    // ------------------------------------------------------------ tag pool
    reg [31:0] alloc, quar, waiting, owner, kill_pend;
    // t_rows and t_cplh are read at the channels' free_tag registers; as RAM,
    // synthesis folded free_tag into the RAM address register and the
    // channel's tag selection became the critical path (fit E1rJdO). t_cplh
    // keeps ramstyle "logic"; t_rows was re-inferred as RAM despite it, so it
    // lives in goblindma_tag_table (Auto RAM Replacement off), below.
    wire [4:0] t_rows_ev, t_rows_f0, t_rows_f1;
    reg [4:0] t_prog [0:31];
    (* ramstyle = "logic" *) reg [3:0] t_cplh [0:31];
    reg [15:0] t_time [0:31];
    reg [8:0] cplh_out;
    reg [12:0] cpld_out;
    reg [15:0] now;
    reg [TICK_LOG2-1:0] tick;

    // first free tag, registered
    reg [4:0] ff_tag;
    reg ff_ok;
    integer i;
    always @(posedge clk) begin
        ff_ok <= 1'b0;
        ff_tag <= 5'd0;
        for (i = 31; i >= 0; i = i - 1)
            if (!alloc[i] && !quar[i]) begin ff_ok <= 1'b1; ff_tag <= i[4:0]; end
    end
    assign grant_tag = ff_tag;

    // Admission per channel, registered from the presented request. A
    // channel always drops rq_valid for at least a cycle between requests
    // (a grant, or a withdrawn descriptor fetch), and a new request can
    // differ in size (Phase C: a fetch of up to 8 rows, then a data read of
    // read_rows), so admission computed while rq_valid was low is not used:
    // a new request waits one cycle for its own check (sim: CplD 206/200
    // without this). blk holds off the cycle after a grant, so the counters
    // include every grant when adm_ok is used.
    reg [1:0] adm_ok;
    wire [3:0] req_h [0:1];
    assign req_h[0] = 4'(({4'd0, rq_rows[0]} + {8'd0, rq_addr[0][5]} + 9'd1) >> 1);
    assign req_h[1] = 4'(({4'd0, rq_rows[1]} + {8'd0, rq_addr[1][5]} + 9'd1) >> 1);
    always @(posedge clk) begin
        adm_ok[0] <= rq_valid[0] && cplh_out + {5'd0, req_h[0]} <= {1'b0, cpl_spc_header}
                     && cpld_out + {7'd0, rq_rows[0], 1'b0} <= {1'b0, cpl_spc_data};
        adm_ok[1] <= rq_valid[1] && cplh_out + {5'd0, req_h[1]} <= {1'b0, cpl_spc_header}
                     && cpld_out + {7'd0, rq_rows[1], 1'b0} <= {1'b0, cpl_spc_data};
    end

    reg blk, rq_last;
    wire [1:0] rq_cand = rq_valid & adm_ok & {2{ff_ok && rd_ready && cfg_bme && !blk}};
    wire rq_pick = rq_cand[1] && (!rq_cand[0] || !rq_last);   // 1: channel 1
    assign rq_grant = rq_cand == 2'b00 ? 2'b00 : rq_pick ? 2'b10 : 2'b01;
    wire g_any = |rq_grant;
    wire [63:0] g_addr = rq_pick ? rq_addr[1] : rq_addr[0];
    wire [4:0] g_rows = rq_pick ? rq_rows[1] : rq_rows[0];
    wire [3:0] g_h = rq_pick ? req_h[1] : req_h[0];
    assign rd_valid = g_any;
    assign rd_addr = g_addr[63:2];
    assign rd_is64 = g_addr[63:32] != 32'd0;
    assign rd_tag = ff_tag;
    assign rd_rows = g_rows;
    goblindma_tag_table #(.WIDTH(5)) t_rows_table (
        .clk(clk), .we(g_any), .waddr(ff_tag), .wdata(g_rows),
        .ra0(ev_tag), .rd0(t_rows_ev),
        .ra1(free_tag[0]), .rd1(t_rows_f0),
        .ra2(free_tag[1]), .rd2(t_rows_f1));

    // ---- events (always accepted; one per cycle)
    // Lookup stage (2.5, 2026-11-19): the event is registered together with
    // its tag's t_prog and t_rows, so the 32-way table read no longer shares
    // a cycle with the progress check and the t_prog write (it was the
    // engine's worst setup path, +0.201 ns in 1H2ej2). Same-cycle writes are
    // forwarded: the checked event ahead updating the same tag, and a grant
    // of that tag (t_prog 0, t_rows g_rows). Tag state (alloc, waiting,
    // quar, owner) is still read in the check cycle. Cost: one cycle of
    // event latency; one event per cycle as before.
    assign ev_ready = 1'b1;
    reg e_valid, e_last;
    reg [4:0] e_tag, e_rows, e_prog, e_trows;
    reg [3:0] e_first_row;
    reg [2:0] e_error;
    wire e_upd;                                   // checked event writes t_prog this cycle
    wire [5:0] ev_prog_next;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) e_valid <= 1'b0;
        else e_valid <= ev_valid;
    end
    always @(posedge clk) begin
        e_tag <= ev_tag; e_first_row <= ev_first_row; e_rows <= ev_rows;
        e_last <= ev_last; e_error <= ev_error;
        e_prog <= (e_upd && e_tag == ev_tag) ? ev_prog_next[4:0]
                : (g_any && ff_tag == ev_tag) ? 5'd0 : t_prog[ev_tag];
        e_trows <= (g_any && ff_tag == ev_tag) ? g_rows : t_rows_ev;
    end
    wire ev_ok_tag = alloc[e_tag] && !quar[e_tag] && waiting[e_tag];
    assign ev_prog_next = {1'b0, e_prog} + {1'b0, e_rows};
    wire ev_bad = e_error != 3'd0 || {1'b0, e_first_row} != e_prog
                  || (e_last ? ev_prog_next != {1'b0, e_trows} : ev_prog_next >= {1'b0, e_trows});
    wire ev_now = e_valid && ev_ok_tag;
    wire ev_gone = ev_now && ev_bad;
    wire ev_done = ev_now && !ev_bad && e_last;
    assign e_upd = ev_now && !ev_bad;

    // ---- timeout scan, one tag per cycle; skipped when an event takes the gone port
    reg [4:0] scan;
    reg [4:0] scan_q;
    reg [15:0] scan_time_q;
    reg scan_valid_q;
    wire [15:0] age = now - scan_time_q;
    wire to_now = scan_valid_q && alloc[scan_q] && waiting[scan_q] && !quar[scan_q]
                  && age > 16'(TIMEOUT_TICKS) && !ev_gone
                  && !(e_valid && e_tag == scan_q)
                  && !(g_any && ff_tag == scan_q)
                  && !(free_valid[0] && free_tag[0] == scan_q)
                  && !(free_valid[1] && free_tag[1] == scan_q);
    always @(posedge clk) begin
        scan_q <= scan;
        scan_time_q <= t_time[scan];
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) scan_valid_q <= 1'b0;
        else scan_valid_q <= !(g_any && ff_tag == scan)
                            && !(e_valid && e_tag == scan)
                            && !(free_valid[0] && free_tag[0] == scan)
                            && !(free_valid[1] && free_tag[1] == scan);
    end

    // ---- kill pusher
    reg [4:0] kp_tag;
    reg kp_ok;
    always @(*) begin
        kp_ok = 1'b0; kp_tag = 5'd0;
        for (i = 31; i >= 0; i = i - 1) if (kill_pend[i]) begin kp_ok = 1'b1; kp_tag = i[4:0]; end
    end
    assign kill_valid = kp_ok;
    assign kill_tag = kp_tag;

    // ---- frees from the channels
    wire [31:0] free_mask = (free_valid[0] ? (32'd1 << free_tag[0]) : 32'd0)
                          | (free_valid[1] ? (32'd1 << free_tag[1]) : 32'd0);
    wire [8:0] free_h = (free_valid[0] ? {5'd0, t_cplh[free_tag[0]]} : 9'd0)
                      + (free_valid[1] ? {5'd0, t_cplh[free_tag[1]]} : 9'd0);
    wire [12:0] free_d = (free_valid[0] ? {7'd0, t_rows_f0, 1'b0} : 13'd0)
                       + (free_valid[1] ? {7'd0, t_rows_f1, 1'b0} : 13'd0);
    wire [31:0] grant_mask = g_any ? (32'd1 << ff_tag) : 32'd0;
    wire [31:0] ev_mask = ev_now ? (32'd1 << e_tag) : 32'd0;
    wire [31:0] to_mask = to_now ? (32'd1 << scan_q) : 32'd0;
    // UR/CA end the request: nothing more can arrive for it. The tag is not
    // quarantined; its channel frees it (gone_final), releasing the reservation.
    wire ev_final = ev_gone && (e_error == 3'd1 || e_error == 3'd2);

    // Starvation: nothing outstanding that will ever return its reservation,
    // and the request still cannot go. Held for 15 cycles to cover the
    // registered admission and free-tag state.
    wire live = (alloc & ~quar) != 32'd0;
    reg [3:0] stuck_cnt [0:1];
    assign starved = {stuck_cnt[1] == 4'd15, stuck_cnt[0] == 4'd15};
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            stuck_cnt[0] <= 4'd0; stuck_cnt[1] <= 4'd0;
        end else begin
            stuck_cnt[0] <= (rq_valid[0] && !live && !(adm_ok[0] && ff_ok) && stuck_cnt[0] != 4'd15)
                            ? stuck_cnt[0] + 4'd1 : 4'd0;
            stuck_cnt[1] <= (rq_valid[1] && !live && !(adm_ok[1] && ff_ok) && stuck_cnt[1] != 4'd15)
                            ? stuck_cnt[1] + 4'd1 : 4'd0;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            alloc <= 32'd0; quar <= 32'd0; waiting <= 32'd0; owner <= 32'd0; kill_pend <= 32'd0;
            cplh_out <= 9'd0; cpld_out <= 13'd0;
            now <= 16'd0; tick <= {TICK_LOG2{1'b0}};
            blk <= 1'b0; rq_last <= 1'b0; scan <= 5'd0;
            done_valid_q <= 2'b00; gone_valid_q <= 2'b00; gone_final_q <= 1'b0;
            tags_quarantined <= 6'd0; stray_events <= 16'd0;
        end else begin
            if (cfg_bme) begin
                tick <= tick + 1'b1;
                if (&tick) now <= now + 16'd1;
            end
            blk <= g_any;
            if (g_any) rq_last <= rq_pick;
            scan <= scan + 5'd1;

            alloc <= (alloc | grant_mask) & ~free_mask;
            owner <= g_any ? ((owner & ~grant_mask) | (rq_pick ? grant_mask : 32'd0)) : owner;
            waiting <= (waiting | grant_mask) & ~((ev_done || ev_gone) ? ev_mask : 32'd0) & ~to_mask;
            quar <= quar | ((ev_gone && !ev_final) ? ev_mask : 32'd0) | to_mask;
            // Disarm in the edge: progress mismatches (the edge may still
            // hold the tag armed) and timeouts. Edge-reported errors are
            // already disarmed there.
            kill_pend <= (kill_pend | to_mask
                          | ((ev_gone && e_error == 3'd0) ? ev_mask : 32'd0))
                         & ~((kp_ok && kill_ready) ? (32'd1 << kp_tag) : 32'd0);
            cplh_out <= cplh_out + (g_any ? {5'd0, g_h} : 9'd0) - free_h;
            cpld_out <= cpld_out + (g_any ? {7'd0, g_rows, 1'b0} : 13'd0) - free_d;
            tags_quarantined <= tags_quarantined + {5'd0, ev_gone && !ev_final} + {5'd0, to_now};
            if (e_valid && !ev_ok_tag) stray_events <= stray_events + 16'd1;

            // notifications to the owning channel (registered)
            done_valid_q <= ev_done ? (owner[e_tag] ? 2'b10 : 2'b01) : 2'b00;
            done_tag_q <= e_tag;
            gone_valid_q <= ev_gone ? (owner[e_tag] ? 2'b10 : 2'b01)
                          : to_now ? (owner[scan_q] ? 2'b10 : 2'b01) : 2'b00;
            gone_tag_q <= ev_gone ? e_tag : scan_q;
            gone_code_q <= ev_gone ? 3'd2 : 3'd3;
            gone_final_q <= ev_final;
        end
    end
    always @(posedge clk) begin
        if (g_any) begin
            t_prog[ff_tag] <= 5'd0;
            t_cplh[ff_tag] <= g_h;
            t_time[ff_tag] <= now;
        end
        if (e_upd) t_prog[e_tag] <= ev_prog_next[4:0];
    end

    // ------------------------------------------------------------ reorder RAM reads
    reg rr_last;
    reg [2:0] rr_v;
    reg [2:0] rr_ch;
    wire rr_pick = rr_req[1] && (!rr_req[0] || !rr_last);
    assign rr_gnt = rr_req == 2'b00 ? 2'b00 : rr_pick ? 2'b10 : 2'b01;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rr_en <= 1'b0; rr_last <= 1'b0; rr_v <= 3'd0; rr_ch <= 3'd0;
        end else begin
            rr_en <= |rr_req;
            if (|rr_req) begin
                rr_addr <= rr_pick ? ch_rr_addr[1] : ch_rr_addr[0];
                rr_last <= rr_pick;
            end
            rr_v <= {rr_v[1:0], |rr_req};
            rr_ch <= {rr_ch[1:0], rr_pick};
        end
    end
    assign rr_dvalid = {rr_v[2] && rr_ch[2], rr_v[2] && !rr_ch[2]};

    // ------------------------------------------------------------ posted stream
    localparam [1:0] P_IDLE = 2'd0, P_ROWS = 2'd1, P_HDR = 2'd2;
    reg [1:0] pstate;
    reg p_ch, p_last, p_half, p_msi;
    reg [4:0] p_left, p_rows, p_msi_num;
    reg [63:0] p_addr;
    reg [127:0] p_cq;
    wire p_pick = pp_valid[1] && (!pp_valid[0] || !p_last);
    assign pp_grant = (pstate == P_IDLE && |pp_valid) ? (p_pick ? 2'b10 : 2'b01) : 2'b00;
    wire p_src_valid = p_half ? 1'b1 : pr_valid[p_ch];
    assign wd_valid = pstate == P_ROWS && p_src_valid;
    assign wd_row = p_half ? {128'd0, p_cq} : pr_row[p_ch];
    assign pr_pop = (pstate == P_ROWS && !p_half && wd_ready && pr_valid[p_ch]) ? (p_ch ? 2'b10 : 2'b01) : 2'b00;
    assign wh_valid = pstate == P_HDR;
    assign wh_addr = p_addr[63:2];
    assign wh_is64 = p_addr[63:32] != 32'd0;
    assign wh_rows = p_rows;
    assign wh_half = p_half;
    assign wh_msi = p_msi;
    assign wh_msi_num = p_msi_num;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pstate <= P_IDLE; p_last <= 1'b0;
        end else case (pstate)
            P_IDLE: if (|pp_valid) begin
                p_ch <= p_pick; p_last <= p_pick;
                p_addr <= p_pick ? pp_addr[1] : pp_addr[0];
                p_rows <= p_pick ? pp_rows[1] : pp_rows[0];
                p_left <= p_pick ? (pp_half[1] ? 5'd1 : pp_rows[1]) : (pp_half[0] ? 5'd1 : pp_rows[0]);
                p_half <= p_pick ? pp_half[1] : pp_half[0];
                p_msi <= p_pick ? pp_msi[1] : pp_msi[0];
                p_msi_num <= p_pick ? pp_msi_num[1] : pp_msi_num[0];
                p_cq <= p_pick ? pp_cq[1] : pp_cq[0];
                pstate <= P_ROWS;
            end
            P_ROWS: if (wd_valid && wd_ready) begin
                p_left <= p_left - 5'd1;
                if (p_left == 5'd1) pstate <= P_HDR;
            end
            P_HDR: if (wh_ready) pstate <= P_IDLE;
            default: pstate <= P_IDLE;
        endcase
    end

    // ------------------------------------------------------------ DDR line port
    wire dma_rvalid, dma_wdone, dma_werr;
    wire [7:0] line_events;
    // The arbiter's pick reaches the lease adapter's page compare through one
    // elastic register stage (fit mNFavL: 13-14 levels from the pick into
    // goblindma_ddr|a_hit, -1.47 ns). Full rate, +1 cycle per line; the
    // owner queues are pushed at the arbiter, so order is unchanged.
    wire a_valid, a_ready, a_write, a_role;
    wire [25:0] a_addr;
    wire [511:0] a_wdata;
    wire [63:0] a_be;
    // The arbiter's per-line pick (batch count vs weight, idle limit, both
    // channels' valid) must not steer the address before this register:
    // fit 8qLVb7 failed AFI by 0.506 ns through 10 levels from b_cnt/w_*/
    // l_last into the 26-bit address select. The slice carries both
    // candidate addresses; for a DMA line the registered write bit is the
    // pick (H2C writes, C2H reads), so the select runs from registers.
    wire [25:0] q_addr0, q_addr1;
    goblindma_line_slice #(.WIDTH(630)) line_out (
        .clk(clk), .reset_n(rst_n), .clear(1'b0),
        .in_valid(a_valid), .in_ready(a_ready),
        .in_data({a_role, a_write, a_role ? role_addr : cl_addr[0], cl_addr[1], a_wdata, a_be}),
        .out_valid(ln_valid), .out_ready(ln_ready),
        .out_data({ln_role, ln_write, q_addr0, q_addr1, ln_wdata, ln_be}));
    assign ln_addr = (ln_role || ln_write) ? q_addr0 : q_addr1;
    goblindma_line_arbiter line_arb (
        .clk(clk), .rst_n(rst_n), .pol_cfg(pol_cfg),
        .role_batch(role_batch == 0 ? 8'd4 : role_batch),
        .c2h_batch(c2h_batch == 0 ? pol_cfg[8:1] : c2h_batch),
        .dma_valid(cl_valid), .dma_ready(cl_ready), .dma_addr({cl_addr[1], cl_addr[0]}),
        .dma_be(64'hffffffffffffffff), .dma_wdata(cl_wdata[0]),
        .ln_role(a_role), .role_refused(ln_role_refused),
        .role_valid(role_valid), .role_write(role_write), .role_flush(role_flush),
        .role_ready(role_ready), .role_draining(role_draining), .role_stall(role_stall),
        .role_addr(role_addr), .role_wdata(role_wdata), .role_be(role_be),
        .rd_valid({role_rvalid, dma_rvalid}), .rd_ready({role_rready, cl_rready[1]}),
        .wr_done({role_wdone, dma_wdone}), .wr_error({role_werr, dma_werr}),
        .ln_valid(a_valid), .ln_ready(a_ready), .ln_write(a_write), .ln_addr(a_addr),
        .ln_wdata(a_wdata), .ln_be(a_be), .ln_rvalid(ln_rvalid), .ln_rready(ln_rready),
        .ln_rerr(ln_rerr), .ln_wdone(ln_wdone), .ln_werr(ln_werr),
        .role_stats(role_stats), .role_lookups(role_lookups), .role_refusals(role_refusals),
        .events(line_events));
    assign role_rdata = ln_rdata;
    assign role_rerr = ln_rerr;
    wire [7:0] a_inc = {line_events[7:6], ch_active[1] && !cl_valid[1],
                        ch_active[0] && !cl_valid[0], &ch_active, line_events[2:0]};
    integer ai;
    always @(posedge clk or negedge rst_n)
        if (!rst_n) arb_stats <= 256'd0;
        else for (ai = 0; ai < 8; ai = ai + 1)
            arb_stats[32*ai +: 32] <= arb_stats[32*ai +: 32] + {31'd0, a_inc[ai]};

    reg eng_idle_q;
    always @(posedge clk or negedge rst_n)
        if (!rst_n) eng_idle_q <= 1'b0;
        else eng_idle_q <= &ch_idle && (alloc & ~quar) == 32'd0 && pstate == P_IDLE && edge_idle;
    assign engine_idle = eng_idle_q;

    // Posted drain for reset acknowledgement. p_acc counts posted packets the
    // arbiter accepts; while a channel can still offer packets its snapshot
    // follows p_acc (including this cycle's acceptance). Once it is quiet
    // (in reset) the snapshot freezes, and the channel's writes are all on
    // tx_st when the edge's count reaches it. The edge emits in acceptance
    // order, so the comparison is exact; the mirror only adds delay.
    reg [15:0] p_acc;
    reg [15:0] p_snap [0:1];
    wire p_accept = pstate == P_IDLE && |pp_valid;
    wire [15:0] p_acc_next = p_acc + {15'd0, p_accept};
    wire [15:0] p_gap0 = posted_sent - p_snap[0], p_gap1 = posted_sent - p_snap[1];
    assign posted_done = {!p_gap1[15], !p_gap0[15]};
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            p_acc <= 16'd0; p_snap[0] <= 16'd0; p_snap[1] <= 16'd0;
        end else begin
            p_acc <= p_acc_next;
            if (!ch_quiet[0]) p_snap[0] <= p_acc_next;
            if (!ch_quiet[1]) p_snap[1] <= p_acc_next;
        end
    end

    // Posted-stream wait per channel, for the channel's watchdog: its packet
    // is offered and not granted, or granted and not finished.
    assign post_wait = {(pp_valid[1] && !pp_grant[1]) || (pstate != P_IDLE && p_ch),
                        (pp_valid[0] && !pp_grant[0]) || (pstate != P_IDLE && !p_ch)};

    // Engine reset: acknowledged once both channels finished their resets and
    // the engine is quiescent. A hard-faulted channel never finishes, so the
    // generation does not move and the host escalates to a link reset.
    reg er_q, eng_pend;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            er_q <= 1'b0; eng_pend <= 1'b0; eng_gen <= 4'd0;
            ftick <= {TICK_LOG2{1'b0}}; ftick_p <= 1'b0;
            ddr_stats <= 96'd0;
        end else begin
            er_q <= eng_reset;
            if (eng_reset && !er_q) eng_pend <= 1'b1;
            else if (eng_pend && ch_resetting == 2'b00 && eng_idle_q && kill_pend == 32'd0 && !kp_ok) begin
                eng_pend <= 1'b0;
                eng_gen <= eng_gen + 4'd1;
            end
            ftick <= ftick + 1'b1;
            ftick_p <= &ftick;
            ddr_stats[31:0] <= ddr_stats[31:0] + {31'd0, ln_valid && ln_ready};
            ddr_stats[63:32] <= ddr_stats[63:32] + {31'd0, ln_valid && !ln_ready};
            ddr_stats[95:64] <= ddr_stats[95:64] + {31'd0, |ch_active};
        end
    end

    wire unused = ^{owned[0], owned[1], cl_rready[0]};
endmodule
`default_nettype wire

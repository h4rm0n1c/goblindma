`default_nettype none
`timescale 1ns/1ps
// Video DMA control block (125 MHz) and its crossing to the 200 MHz engine.
// docs/GOBLINDMA_SPEC.md section 6, review F1/F2, docs/GOBLINDMA_CTRL.md.
//
// Inbound requests come from the edge one record at a time (rq_*):
//  - writes: 1 DW with First BE 1111 is executed; anything else is dropped
//    and counted (posted, so nothing is owed to the host) (F1.4);
//  - reads of 1..16 DW complete successfully with one completion; the data
//    is the addressed registers, zero where nothing is mapped (F1.1-2);
//  - longer reads (rq_len 0) get one Completer Abort without data (F1.3).
// BAR2 is the DMA register file below. BAR0 is passed to an Avalon-MM
// master (the platform's control slaves, F2), one DW per access; an access
// that gets no response within AVM_TIMEOUT cycles completes as 0xffffffff
// (reads) or is abandoned (writes) and is counted, so a dead slave can never
// hold a completion back.
//
// Completions are built here as 1..3 ready 256-bit beats (review 2.6):
// 3DW header, a pad DW when Lower Address bit 2 is 0, then the data.
//
// BAR2 register map (byte offsets; RO unless noted):
//   0x000 ID "GDMA"            0x004 VERSION
//   0x008 CAPS  [3:0] channels, [11:4] tags, [14:12] MPS, [18:16] MRRS
//               (tl_cfg encodings), [19] bus master enable
//   0x00c BUSDEV [12:0]
//   0x010 CTRL (RW) [1:0] channel enable, [9:8] channel reset (level),
//               [16] engine reset (level). Setting a reset bit also zeroes
//               that channel's doorbells (both for the engine reset).
//   0x014 STATUS [1:0] channel idle, [2] engine idle, [6:4] ch0 error code,
//               [10:8] ch1 error code, [21:16] quarantined tags,
//               [29:24] usable tags (32 - quarantined)
//   0x018 STRAY_EVENTS [15:0]
//   0x01c CTRL_COUNTERS [15:0] dropped writes, [31:16] Completer Aborts
//   0x020 EDGE_COUNTERS_LO     0x024 EDGE_COUNTERS_HI
//   0x028 CREDITS [31:0]       0x02c CREDITS [63:32]   0x030 CREDITS [71:64]
//   0x034 BAR0_TIMEOUTS [15:0]
//   v1.5 (docs/GOBLINDMA_CTRL.md, "v1.5 register and reset contract"):
//   0x038 FEATURES  [3:0] lifecycle features, [11:8] MSI vectors, [23:16]
//               descriptor bytes, [31:24] CQ entry bytes
//   0x03c RESET_STATUS [3:0] ch0 / [7:4] ch1 / [11:8] engine reset generation
//   0x040 DDR_LINES  0x044 DDR_STALL  0x048 DDR_ACTIVE  (200 MHz counters)
//   0x04c LEASE [15:0] lookups, [31:16] refusals   0x050 FASTPATH_STALL
//   DDR controller ECC CSRs (FEATURES[4]; ddr_ecc_csr_reader, afi_clk), one
//   sweep of reads per snapshot, refreshed about every 0.3 ms:
//   0x054 ECC_CONTROL (CSR 0x130)   0x058 ECC_STATUS (0x131: [0] SBE sticky,
//               [1] DBE sticky, [2] correction dropped, [15:8] SBE count,
//               [23:16] DBE count, [31:24] dropped count)
//   0x05c ECC_ERROR_ADDR (0x132)    0x060 ECC_DROPPED_ADDR (0x133)
//   0x064 ECC_CONFIG (0x134)        0x068 ECC_READER [15:0] sweeps,
//               [16] valid, [17] timeout (sticky)
//   0x06c EVENT_MSI (RW) [4:0] vector, [8] enable; RO [16] platform event
//       pending, [31:24] MSIs requested (FEATURES[6]). While enabled, the
//       rising edge of (event pending AND enable) requests one MSI on the
//       vector, so enabling with an event already queued interrupts at once.
//       The host drains the platform event queue (BAR0 0x30c/0x400/0x314)
//       until it is empty; a later event raises a new edge. A write with
//       enable set and a vector at or above FEATURES[11:8], or other bits
//       set, is dropped (CTRL_COUNTERS).
//   GoblinDMA 2.5 extension (FEATURES[5]; docs/GOBLINDMA_CTRL.md, "2.5 line-port
//   batching and arbitration counters"):
//   0x800 EXT_ID "G25X"   0x804 EXT_VERSION 2   0x808 EXT_LENGTH 0x300 bytes
//   0x80c EXT_CAPS [0] line-port batching, [1] arbitration counters,
//       [2] descriptor prefetch, [3] sequencer input, [4] stop record (Phase C)
//   0x810 POLICY (RW) [0] batching enable (0: v1.5 alternation),
//       [9:8] descriptor prefetch for channels 1/0, [17:16] sequencer input
//       for channels 1/0 (refused unless that channel has a valid grant),
//       [20] sequencer ports driven by the BAR2 test producer (0: the
//       external port) (other bits reserved)
//   0x814 BATCH_LINES (RW) [7:0] 1..128 accepted lines per batch (reset 4)
//   0x818 IDLE_LIMIT (RW) [7:0] 0..255 owner wait cycles (reset 8)
//   0x81c EXT_REJECTS [15:0] rejected 0x810..0x818 writes
//       Policy writes are taken only while both channels are disabled and
//       idle and the value is in range; otherwise dropped and counted here.
//   0x820 / 0x830 CURSORS(ch) [15:0] fetch, [31:16] issue (SQ indices)
//   0x824 / 0x834 QUEUE(ch) [3:0] descriptors fetched and queued
//   0x880 / 0x8a0 STOP(ch), written when the channel stops (error, reset,
//       fault), kept through the reset, cleared when it is next enabled:
//       +0 [0] valid, [15:8] generation, [18:16] status (0: reset or fault)
//       +4 [15:0] retired (SQ_HEAD at the stop)
//       +8 [15:0] issued end: [retired, this) had started moving data;
//          [31:16] fetched end: [issued end, this) fetched, never started
//       +0 [19] the stopping error was a sequencer descriptor's
//   0x900 + 0x80 ch + 0x20 g: GRANT(ch, g), 4 per channel, RW while the
//       channel is disabled and idle (dropped and counted in EXT_REJECTS
//       otherwise, or with nonzero low bits):
//       +0x00 [0] valid, [15:8] context   +0x04 epoch
//       +0x08/+0x0c host base (4 KiB aligned)   +0x10/+0x14 host end (exclusive)
//       +0x18 card base page [19:0]   +0x1c card end page [20:0] (exclusive)
//       Storage: the valid bits are registers (reset to invalid, mirrored
//       with CTRL); every word is also written into a dual-clock RAM per
//       channel and field that the engine reads at 200 MHz (seq_gaddr ->
//       seq_gq, two cycles), and into a 125 MHz RAM for BAR2 readback (read
//       in X_REG's first cycle of each word). The enable reaches the engine through the
//       mirror long after a grant write lands, so the engine never reads a
//       grant while it changes.
//   0xa00 test producer (RW): +0x00/+0x04 host, +0x08 card, +0x0c length,
//       +0x10 [15:0] flags [31:16] cookie, +0x14 [7:0] context [9:8] grant
//       [12] channel [17:16] source, +0x18 epoch, +0x1c job, +0x20 sequence,
//       +0x24 GO: a write offers the descriptor once; reads [7:0] go count,
//       [15:8] taken, [23:16] cancelled
//   0xa40 + 0x20 ch: sequencer status (test sink): +0x00 [15:0] sink
//       records, [31:16] refused offers; +0x04 [2:0] last record status,
//       [18:16] last refusal reason (1 grant, 2 context/epoch, 3 format,
//       4 host range, 5 card range); +0x08 last record bytes; +0x0c [7:0]
//       context [17:16] source; +0x10 epoch; +0x14 job; +0x18 sequence
//   0x840..0x85c arbitration counters (200 MHz, free-running 32-bit):
//       SWITCHES, WR_LINES, BOTH_OFFER, BOTH_ACTIVE, GAP_CH0, GAP_CH1, HOLD,
//       LIMIT_SWITCHES (goblindma_engine.sv, arb_stats)
//   0x100 + 0x40 ch: +0x00 SQ_BASE_LO, +0x04 SQ_BASE_HI, +0x08 SQ_SIZE
//       (log2, 1..15), +0x0c CQ_BASE_LO, +0x10 CQ_BASE_HI, +0x14 CQ_SIZE,
//       +0x18 MSI ([4:0] vector, [8] enable): RW, written only while the
//       channel is disabled (dropped and counted otherwise)
//     +0x20 SQ_TAIL, +0x24 CQ_HEAD: doorbells (RW, read back the last value)
//     +0x28 ERROR [2:0] code, [31:16] cookie; +0x2c SQ_HEAD; +0x30 CQ_TAIL
//     +0x34 FAULT [3:0] code, [7:4] state, [8] hard, [31:16] cookie
//   Configuration writes are taken only while the channel is disabled and
//   idle. CTRL resets are requests: completion shows in RESET_STATUS.
//
// Crossing: every control field (configuration, enables, resets and the
// doorbells) goes to 200 MHz in one word_mirror_cdc word, so the engine
// always sees one coherent snapshot (a doorbell never arrives before the
// enable or the ring base it depends on). Engine status comes back in a
// second mirror. engine_rst_n follows rst200_n only (a link-level reset);
// the BAR2 engine reset is a request (eng_reset) that the engine
// acknowledges in its generation, never a reset of the tag pool.
module goblindma_ctrl #(
    parameter integer RQ_ADDR_BITS = 16,
    parameter integer AVM_TIMEOUT = 255
) (
    // ---- 125 MHz ----
    input  wire          clk125,
    input  wire          rst125_n,
    input  wire          rq_valid,
    output reg           rq_ready,
    input  wire          rq_bar2,
    input  wire          rq_write,
    input  wire [RQ_ADDR_BITS-1:0] rq_addr,
    input  wire [4:0]    rq_len,
    input  wire [3:0]    rq_first_be,
    input  wire [3:0]    rq_last_be,
    input  wire [31:0]   rq_wdata,
    input  wire [28:0]   rq_ctx,       // {requester ID, tag, TC, attr}
    output reg           cp_valid,
    input  wire          cp_ready,
    output reg  [255:0]  cp_beat,
    output reg           cp_sop,
    output reg           cp_eop,
    output reg  [1:0]    cp_empty,
    output reg  [1:0]    cp_nbeats,
    input  wire [12:0]   cfg_busdev_125,
    input  wire [63:0]   edge_counters,
    input  wire [71:0]   cred_snapshot,
    // BAR0 Avalon-MM master (byte address, one DW per access)
    output reg  [RQ_ADDR_BITS-1:0] avm_address,
    output reg           avm_read,
    output reg           avm_write,
    output reg  [31:0]   avm_writedata,
    output wire [3:0]    avm_byteenable,
    input  wire [31:0]   avm_readdata,
    input  wire          avm_readdatavalid,
    input  wire          avm_waitrequest,

    // ---- 200 MHz (engine) ----
    input  wire          clk200,
    input  wire          rst200_n,
    output reg           engine_rst_n,
    output wire          eng_reset,
    output wire [1:0]    ch_enable,
    output wire [1:0]    ch_reset,
    output wire [127:0]  ch_sq_base,
    output wire [7:0]    ch_sq_log2,
    output wire [127:0]  ch_cq_base,
    output wire [7:0]    ch_cq_log2,
    output wire [1:0]    ch_msi_en,
    output wire [9:0]    ch_msi_vec,
    output wire [31:0]   ch_sq_tail,
    output wire [31:0]   ch_cq_head,
    output wire [7:0] role_batch,
    output wire [7:0] c2h_batch,
    input wire [63:0] role_stats,
    output wire [18:0]   pol_cfg,          // {prefetch[1:0], idle_limit, batch_lines, batch_en}
    input  wire [1:0]    ch_idle,
    input  wire [5:0]    ch_err_code,
    input  wire [31:0]   ch_err_cookie,
    input  wire [31:0]   ch_sq_head,
    input  wire [31:0]   ch_cq_tail,
    input  wire [5:0]    tags_quarantined,
    input  wire [15:0]   stray_events,
    input  wire          engine_idle,
    input  wire [3:0]    eng_gen,
    input  wire [7:0]    ch_reset_gen,
    input  wire [49:0]   ch_fault,
    input  wire [95:0]   ddr_stats,
    input  wire [255:0]  arb_stats,
    input  wire [191:0]  pf_stats,         // per channel {stop_rec, q_count, issue, fetch}
    // Phase C sequencer input (200 MHz side)
    output wire [1:0]    seq_en,
    output wire          tp_sel,
    input  wire [3:0]    seq_gaddr,        // per channel grant number (200 MHz)
    output reg  [371:0]  seq_gq,           // per channel {valid, context, epoch, hbase, hend, cbase, cend}, 2 cycles later
    output wire [7:0]    tp_go,
    output wire          tp_ch,
    output wire [159:0]  tp_desc,
    output wire [105:0]  tp_id,
    output wire [1:0]    tp_grant,
    input  wire [63:0]   seq_stats,
    input  wire [15:0]   tp_counts,
    input  wire [303:0]  sink_view,
    input  wire [63:0]   ext_stats,        // {fast-path stall cycles, lease refusals, lease lookups}
    input  wire [191:0]  ecc_stats,        // {reader status, ECC CSR 0x134 .. 0x130}
    input  wire [2:0]    cfg_mps,
    input  wire [2:0]    cfg_mrrs,
    input  wire          cfg_bme,
    // Platform event interrupt (125 MHz): platform_control's event-pending
    // level in; a toggle per requested MSI and its vector out (to the edge)
    input  wire          platform_event,
    output reg           evt_toggle,
    output reg  [4:0]    evt_vec
);
    assign avm_byteenable = 4'hf;

    // ------------------------------------------------------------ control registers (125)
    reg [1:0]  r_enable, r_reset;
    reg        r_eng_reset;
    reg [63:0] r_sq_base [0:1];
    reg [63:0] r_cq_base [0:1];
    reg [3:0]  r_sq_log2 [0:1];
    reg [3:0]  r_cq_log2 [0:1];
    reg [4:0]  r_msi_vec [0:1];
    reg [1:0]  r_msi_en;
    reg [4:0]  r_evt_vec;
    reg        r_evt_en;
    reg [7:0]  n_evt;
    reg [15:0] r_sq_tail [0:1];
    reg [15:0] r_cq_head [0:1];
    reg [15:0] n_dropped, n_ca, n_timeout;
    reg [7:0] r_role_batch, r_c2h_batch;
    reg        r_pol_en;
    reg [1:0]  r_pf;                       // Phase C descriptor prefetch, per channel
    reg [7:0]  r_batch, r_idle;
    reg [15:0] n_ext_rej;
    reg [1:0]  r_seq;                      // Phase C sequencer input, per channel
    reg        r_tpsel;
    reg        g_valid [0:7];              // grants, index {ch, g}; words 1-7 are in RAM
    reg [7:0]  g_ctx [0:7];                // word 0 ctx, mirrored with g_valid
    reg        gw_we;                      // grant word write, one cycle after the request
    reg [5:0]  gw_a;                       // {ch, g, word}
    reg [31:0] gw_d;
    reg [63:0] tp_host;
    reg [31:0] tp_card, tp_len, tp_fc, tp_epoch, tp_job, tp_seqn;
    reg [7:0]  tp_ctx;
    reg [1:0]  tp_g, tp_src;
    reg        tp_c;
    reg [7:0]  r_go;

    // ------------------------------------------------------------ crossings
    localparam integer DOWN_W = 16 + 19 + 1 + 2 + 2 + 2 * (64 + 64 + 4 + 4 + 5 + 1 + 16 + 16)
                                + 2 + 1 + 8 + 64 + 8 + 1 + 160 + 106 + 2;
    localparam integer UP_W = 2 + 6 + 32 + 32 + 32 + 6 + 16 + 1 + 3 + 3 + 1
                              + 4 + 8 + 50 + 96 + 64 + 192 + 64 + 256 + 192 + 64 + 16 + 304;
    wire [7:0] gv_src = {g_valid[7], g_valid[6], g_valid[5], g_valid[4], g_valid[3], g_valid[2], g_valid[1], g_valid[0]};
    wire [7:0] gv200;
    wire [63:0] gx_src = {g_ctx[7], g_ctx[6], g_ctx[5], g_ctx[4], g_ctx[3], g_ctx[2], g_ctx[1], g_ctx[0]};
    wire [63:0] gx200;
    wire [DOWN_W-1:0] down_src = {r_seq, r_tpsel, gv_src, gx_src, r_go, tp_c,
                                  tp_fc[31:16], tp_fc[15:0], tp_len, tp_card, tp_host,
                                  tp_src, tp_ctx, tp_epoch, tp_job, tp_seqn, tp_g,
                                  r_role_batch, r_c2h_batch, r_pf, r_idle, r_batch, r_pol_en, r_eng_reset, r_enable, r_reset,
                                  r_sq_base[1], r_sq_base[0], r_cq_base[1], r_cq_base[0],
                                  r_sq_log2[1], r_sq_log2[0], r_cq_log2[1], r_cq_log2[0],
                                  r_msi_vec[1], r_msi_vec[0], r_msi_en,
                                  r_sq_tail[1], r_sq_tail[0], r_cq_head[1], r_cq_head[0]};
    wire [DOWN_W-1:0] down_dst;
    wire down_pending;
    word_mirror_cdc #(.WIDTH(DOWN_W)) ctrl_mirror (
        .source_clk(clk125), .source_reset_n(rst125_n), .source_word(down_src),
        .source_pending(down_pending),
        .destination_clk(clk200), .destination_reset_n(rst200_n), .destination_word(down_dst));
    wire eng_reset_200;
    assign {seq_en, tp_sel, gv200, gx200, tp_go, tp_ch, tp_desc, tp_id, tp_grant, role_batch, c2h_batch, pol_cfg, eng_reset_200, ch_enable, ch_reset, ch_sq_base, ch_cq_base, ch_sq_log2, ch_cq_log2,
            ch_msi_vec, ch_msi_en, ch_sq_tail, ch_cq_head} = down_dst;

    // ------------------------------------------------------------ grant RAMs
    // Engine copy: per channel and word 1-7, 4 entries, written at 125 MHz,
    // read at 200 MHz with a registered address and a registered output.
    // Word 0 (valid, ctx) crosses in the control mirror instead: as a 4 x 8
    // RAM it was left in registers by synthesis (fit VVWmHv), an
    // unsynchronised 125 -> 200 MHz path.
    genvar gc, gf;
    wire [31:0] gr_q [0:1][1:7];
    reg  [1:0]  gr_a1 [0:1];
    generate
        for (gc = 0; gc < 2; gc = gc + 1) begin : g_gch
            for (gf = 1; gf < 8; gf = gf + 1) begin : g_gf
                (* ramstyle = "M20K, no_rw_check" *) reg [31:0] m [0:3];
                reg [31:0] q;
                // synthesis translate_off
                initial for (int i = 0; i < 4; i++) m[i] = 32'd0;
                // synthesis translate_on
                always @(posedge clk125) if (gw_we && gw_a[5] == (gc == 1) && gw_a[2:0] == 3'(gf)) m[gw_a[4:3]] <= gw_d;
                always @(posedge clk200) q <= m[seq_gaddr[2*gc +: 2]];
                assign gr_q[gc][gf] = q;
            end
            // {ch, g}: an explicit 3-bit index (Quartus warned 10027 on 4 * gc + g)
            localparam [2:0] GB = 3'(4 * gc);
            wire [2:0] gi = GB | {1'b0, gr_a1[gc]};
            always @(posedge clk200) begin
                gr_a1[gc] <= seq_gaddr[2*gc +: 2];
                seq_gq[186*gc +: 186] <= {gv200[gi], gx200[{gi, 3'b000} +: 8], gr_q[gc][1],
                                          gr_q[gc][3], gr_q[gc][2][31:12], gr_q[gc][5], gr_q[gc][4][31:12],
                                          gr_q[gc][6][19:0], gr_q[gc][7][20:0]};
            end
        end
    endgenerate

    always @(posedge clk200 or negedge rst200_n)
        if (!rst200_n) engine_rst_n <= 1'b0;
        else engine_rst_n <= 1'b1;
    assign eng_reset = eng_reset_200;

    wire [UP_W-1:0] up_src = {ch_idle, ch_err_code, ch_err_cookie, ch_sq_head, ch_cq_tail,
                              tags_quarantined, stray_events, engine_idle, cfg_mps, cfg_mrrs, cfg_bme,
                              eng_gen, ch_reset_gen, ch_fault, ddr_stats, ext_stats, ecc_stats,
                              role_stats, arb_stats, pf_stats, seq_stats, tp_counts, sink_view};
    wire [UP_W-1:0] up_dst;
    wire up_pending;
    word_mirror_cdc #(.WIDTH(UP_W)) status_mirror (
        .source_clk(clk200), .source_reset_n(rst200_n), .source_word(up_src),
        .source_pending(up_pending),
        .destination_clk(clk125), .destination_reset_n(rst125_n), .destination_word(up_dst));
    wire [1:0]  s_idle;
    wire [5:0]  s_err;
    wire [31:0] s_cookie, s_sq_head, s_cq_tail;
    wire [5:0]  s_quar;
    wire [15:0] s_stray;
    wire        s_eng_idle, s_bme;
    wire [2:0]  s_mps, s_mrrs;
    wire [3:0]  s_eng_gen;
    wire [7:0]  s_rgen;
    wire [49:0] s_fault;
    wire [95:0] s_ddr;
    wire [63:0] s_ext;
    wire [191:0] s_ecc;
    wire [63:0] s_role;
    wire [255:0] s_arb;
    wire [191:0] s_pf;
    wire [63:0]  s_seq;
    wire [15:0]  s_tp;
    wire [303:0] s_sink;
    assign {s_idle, s_err, s_cookie, s_sq_head, s_cq_tail, s_quar, s_stray, s_eng_idle,
            s_mps, s_mrrs, s_bme, s_eng_gen, s_rgen, s_fault, s_ddr, s_ext, s_ecc, s_role, s_arb, s_pf,
            s_seq, s_tp, s_sink} = up_dst;
    // per channel: [15:0] fetch, [31:16] issue, [35:32] queued, [95:36] stop record
    // {fetched, issued, retired, status, gen, valid}
    wire [95:0] s_pfc0 = s_pf[95:0], s_pfc1 = s_pf[191:96];
    wire [24:0] s_f0 = s_fault[24:0], s_f1 = s_fault[49:25];

    // ------------------------------------------------------------ BAR2 read mux
    function [31:0] reg_read(input [RQ_ADDR_BITS-1:0] a);
        begin
            reg_read = 32'd0;
            if (a[RQ_ADDR_BITS-1:8] == 0) begin
                case (a[7:2])
                    6'h00: reg_read = 32'h414d_4447;          // "GDMA"
                    6'h01: reg_read = 32'h0001_0007;          // version 1.7 (1.5 + 2.5 extension + Phase C)
                    6'h02: reg_read = {12'd0, s_bme, s_mrrs, 1'b0, s_mps, 8'd32, 4'd2};
                    6'h03: reg_read = {19'd0, cfg_busdev_125};
                    6'h04: reg_read = {15'd0, r_eng_reset, 6'd0, r_reset, 6'd0, r_enable};
                    6'h05: reg_read = {2'd0, 6'd32 - s_quar, 2'd0, s_quar, 5'd0, s_err[5:3], 1'b0,
                                       s_err[2:0], 1'b0, s_eng_idle, s_idle};
                    6'h06: reg_read = {16'd0, s_stray};
                    6'h07: reg_read = {n_ca, n_dropped};
                    6'h08: reg_read = edge_counters[31:0];
                    6'h09: reg_read = edge_counters[63:32];
                    6'h0a: reg_read = cred_snapshot[31:0];
                    6'h0b: reg_read = cred_snapshot[63:32];
                    6'h0c: reg_read = {24'd0, cred_snapshot[71:64]};
                    6'h0d: reg_read = {16'd0, n_timeout};
                    6'h0e: reg_read = {8'd16, 8'd32, 4'd0, 4'd4, 4'd7, 4'hf};   // FEATURES ([5] extension, [6] event MSI)
                    6'h0f: reg_read = {20'd0, s_eng_gen, s_rgen};                // RESET_STATUS
                    6'h10: reg_read = s_ddr[31:0];                               // DDR_LINES
                    6'h11: reg_read = s_ddr[63:32];                              // DDR_STALL
                    6'h12: reg_read = s_ddr[95:64];                              // DDR_ACTIVE
                    6'h13: reg_read = s_ext[31:0];                               // LEASE
                    6'h14: reg_read = s_ext[63:32];                              // FASTPATH_STALL
                    6'h15: reg_read = s_ecc[31:0];                               // ECC_CONTROL
                    6'h16: reg_read = s_ecc[63:32];                              // ECC_STATUS
                    6'h17: reg_read = s_ecc[95:64];                              // ECC_ERROR_ADDR
                    6'h18: reg_read = s_ecc[127:96];                             // ECC_DROPPED_ADDR
                    6'h19: reg_read = s_ecc[159:128];                            // ECC_CONFIG
                    6'h1a: reg_read = s_ecc[191:160];                            // ECC_READER
                    6'h1b: reg_read = {n_evt, 7'd0, platform_event, 7'd0, r_evt_en, 3'd0, r_evt_vec}; // EVENT_MSI
                    default: reg_read = 32'd0;
                endcase
            end else if (a[RQ_ADDR_BITS-1:8] == 8) begin    // 0x800..0x8ff: 2.5 extension
                case (a[7:2])
                    6'h00: reg_read = 32'h5835_3247;          // "G25X"
                    6'h01: reg_read = 32'd2;
                    6'h02: reg_read = 32'h300;
                    6'h03: reg_read = 32'h3f;                 // batching, counters, prefetch, sequencer, stop record
                    6'h04: reg_read = {11'd0, r_tpsel, 2'd0, r_seq, 6'd0, r_pf, 7'd0, r_pol_en};
                    6'h05: reg_read = {24'd0, r_batch};
                    6'h06: reg_read = {24'd0, r_idle};
                    6'h07: reg_read = {16'd0, n_ext_rej};
                    6'h0a: reg_read = {24'd0, r_role_batch};
                    6'h0b: reg_read = {24'd0, r_c2h_batch};
                    6'h18: reg_read = s_role[31:0];
                    6'h19: reg_read = s_role[63:32];
                    6'h10, 6'h11, 6'h12, 6'h13, 6'h14, 6'h15, 6'h16, 6'h17:
                        reg_read = s_arb[32*a[4:2] +: 32];
                    6'h08: reg_read = s_pfc0[31:0];                       // CURSORS(0)
                    6'h09: reg_read = {28'd0, s_pfc0[35:32]};             // QUEUE(0)
                    6'h0c: reg_read = s_pfc1[31:0];                       // CURSORS(1)
                    6'h0d: reg_read = {28'd0, s_pfc1[35:32]};             // QUEUE(1)
                    6'h20: reg_read = {12'd0, s_seq[19], s_pfc0[47:45], s_pfc0[44:37], 7'd0, s_pfc0[36]};  // STOP(0)
                    6'h21: reg_read = {16'd0, s_pfc0[63:48]};
                    6'h22: reg_read = s_pfc0[95:64];
                    6'h28: reg_read = {12'd0, s_seq[51], s_pfc1[47:45], s_pfc1[44:37], 7'd0, s_pfc1[36]};  // STOP(1)
                    6'h29: reg_read = {16'd0, s_pfc1[63:48]};
                    6'h2a: reg_read = s_pfc1[95:64];
                    default: reg_read = 32'd0;
                endcase
            end else if (a[RQ_ADDR_BITS-1:8] == 10) begin   // 0xa00..0xaff: test producer, sequencer status
                if (a[7:6] == 2'd0) begin
                    case (a[5:2])
                        4'h0: reg_read = tp_host[31:0];
                        4'h1: reg_read = tp_host[63:32];
                        4'h2: reg_read = tp_card;
                        4'h3: reg_read = tp_len;
                        4'h4: reg_read = tp_fc;
                        4'h5: reg_read = {14'd0, tp_src, 3'd0, tp_c, 2'd0, tp_g, tp_ctx};
                        4'h6: reg_read = tp_epoch;
                        4'h7: reg_read = tp_job;
                        4'h8: reg_read = tp_seqn;
                        4'h9: reg_read = {8'd0, s_tp[15:8], s_tp[7:0], r_go};
                        default: reg_read = 32'd0;
                    endcase
                end else if (a[7:6] == 2'd1) begin
                    // 0xa40 + 0x20 ch; record [26:0] bytes, [29:27] status,
                    // [61:30] sequence, [93:62] job, [125:94] epoch, [133:126] context, [135:134] source
                    case (a[4:2])
                        3'd0: reg_read = {s_seq[32*a[5] +: 16], s_sink[152*a[5] +: 16]};
                        3'd1: reg_read = {13'd0, s_seq[32*a[5] + 16 +: 3], 13'd0, s_sink[152*a[5] + 16 + 27 +: 3]};
                        3'd2: reg_read = {5'd0, s_sink[152*a[5] + 16 +: 27]};
                        3'd3: reg_read = {14'd0, s_sink[152*a[5] + 16 + 134 +: 2], 8'd0, s_sink[152*a[5] + 16 + 126 +: 8]};
                        3'd4: reg_read = s_sink[152*a[5] + 16 + 94 +: 32];
                        3'd5: reg_read = s_sink[152*a[5] + 16 + 62 +: 32];
                        3'd6: reg_read = s_sink[152*a[5] + 16 + 30 +: 32];
                        default: reg_read = 32'd0;
                    endcase
                end
            end else if (a[RQ_ADDR_BITS-1:7] == 2) begin    // 0x100..0x17f: channel c
                case (a[5:2])
                    4'h0: reg_read = r_sq_base[a[6]][31:0];
                    4'h1: reg_read = r_sq_base[a[6]][63:32];
                    4'h2: reg_read = {28'd0, r_sq_log2[a[6]]};
                    4'h3: reg_read = r_cq_base[a[6]][31:0];
                    4'h4: reg_read = r_cq_base[a[6]][63:32];
                    4'h5: reg_read = {28'd0, r_cq_log2[a[6]]};
                    4'h6: reg_read = {23'd0, r_msi_en[a[6]], 3'd0, r_msi_vec[a[6]]};
                    4'h8: reg_read = {16'd0, r_sq_tail[a[6]]};
                    4'h9: reg_read = {16'd0, r_cq_head[a[6]]};
                    4'ha: reg_read = {s_cookie[16*a[6] +: 16], 13'd0, s_err[3*a[6] +: 3]};
                    4'hb: reg_read = {16'd0, s_sq_head[16*a[6] +: 16]};
                    4'hc: reg_read = {16'd0, s_cq_tail[16*a[6] +: 16]};
                    4'hd: reg_read = a[6] ? {s_f1[24:9], 7'd0, s_f1[8:0]} : {s_f0[24:9], 7'd0, s_f0[8:0]};
                    default: reg_read = 32'd0;
                endcase
            end
        end
    endfunction

    // ------------------------------------------------------------ request executor
    localparam [2:0] X_IDLE = 3'd0, X_REG = 3'd1, X_AVM = 3'd2, X_AVW = 3'd3,
                     X_BUILD = 3'd4, X_SEND = 3'd5;
    reg [2:0]  xs;
    reg        q_bar2, q_ca;
    reg [RQ_ADDR_BITS-1:0] q_addr;
    reg [4:0]  q_len, q_i;
    reg [3:0]  q_fbe, q_lbe;
    reg [28:0] q_ctx;
    reg [31:0] data [0:15];
    reg [7:0]  avm_cnt;
    reg        avm_acc;      // the current read command was accepted
    reg [3:0]  stale;        // accepted reads abandoned without data
    reg [767:0] cbuf;
    reg [1:0]  c_nb, c_k;
    reg [1:0]  c_last_empty;

    // Completion fields (from the latched request).
    wire [1:0] fb = q_fbe[0] ? 2'd0 : q_fbe[1] ? 2'd1 : q_fbe[2] ? 2'd2 : q_fbe[3] ? 2'd3 : 2'd0;
    wire [2:0] fb_last = q_fbe[3] ? 3'd3 : q_fbe[2] ? 3'd2 : q_fbe[1] ? 3'd1 : 3'd0;
    wire [1:0] lz = q_lbe[3] ? 2'd0 : q_lbe[2] ? 2'd1 : q_lbe[1] ? 2'd2 : 2'd3;
    wire [2:0] lz_full = q_lbe == 4'd0 ? 3'd4 : {1'b0, lz};
    wire [11:0] bc = q_ca ? 12'd0
                   : (q_len == 5'd1) ? (q_fbe == 4'd0 ? 12'd1 : {9'd0, fb_last - {1'b0, fb}} + 12'd1)
                   : ({5'd0, q_len, 2'b00} - {10'd0, fb} - {9'd0, lz_full});
    wire [6:0] la = {q_addr[6:2], q_ca ? 2'b00 : fb};
    wire pad = !la[2];
    wire [9:0] c_len = q_ca ? 10'd0 : {5'd0, q_len};
    wire [95:0] hdr = {q_ctx[28:13], q_ctx[12:5], 1'b0, la,
                       cfg_busdev_125, 3'b000, q_ca ? 3'b100 : 3'b000, 1'b0, bc,
                       q_ca ? 3'b000 : 3'b010, 5'b01010, 1'b0, q_ctx[4:2], 4'b0, 2'b00, q_ctx[1:0], 2'b00, c_len};
    // hdr is {DW2, DW1, DW0}; DW0 lands in bits [31:0] of the first beat.
    wire [511:0] data_flat = {data[15], data[14], data[13], data[12], data[11], data[10], data[9], data[8],
                              data[7], data[6], data[5], data[4], data[3], data[2], data[1], data[0]};
    wire [4:0] n_dw = 5'd3 + (q_ca ? 5'd0 : {4'd0, pad} + q_len);           // 3..20
    wire [1:0] n_beats = n_dw > 5'd16 ? 2'd3 : n_dw > 5'd8 ? 2'd2 : 2'd1;
    wire [4:0] last_dw = n_dw - {n_beats - 2'd1, 3'b000};                    // 1..8 in the last beat
    wire [4:0] last_qw5 = ({1'b0, last_dw[3:0]} + 5'd1) >> 1;
    wire [3:0] last_qw = last_qw5[3:0];
    wire [1:0] last_empty = 2'(4'd4 - last_qw);

    // address of the DW being read (q_addr + 4 * q_i), kept as a register so
    // the register read mux starts at a flop
    reg [RQ_ADDR_BITS-1:0] cur_addr;
    // Readback copy at 125 MHz: {ch, g, word}.
    (* ramstyle = "M20K, no_rw_check" *) reg [31:0] grb [0:63];
    reg [31:0] grb_q;
    reg grb_wait;
    reg [31:0] reg_q;
    // synthesis translate_off
    initial for (int i = 0; i < 64; i++) grb[i] = 32'd0;
    // synthesis translate_on
    always @(posedge clk125) begin
        if (gw_we) grb[gw_a] <= gw_d;
        grb_q <= grb[cur_addr[7:2]];
    end
    wire ch_sel = rq_addr[6];
    wire chan_window = rq_addr[RQ_ADDR_BITS-1:7] == 2;
    wire cfg_write_ok = !r_enable[ch_sel] && s_idle[ch_sel];
    wire ext_window = rq_addr[RQ_ADDR_BITS-1:8] == 8;
    wire ext_write_ok = r_enable == 2'b00 && s_idle == 2'b11;
    wire grant_window = rq_addr[RQ_ADDR_BITS-1:8] == 9;
    wire [2:0] gsel = rq_addr[7:5];
    wire grant_write_ok = !r_enable[rq_addr[7]] && s_idle[rq_addr[7]];
    wire tp_window = rq_addr[RQ_ADDR_BITS-1:6] == 40;      // 0xa00..0xa3f
    // reserved bits of each grant word zero (low 12 of the host addresses)
    reg grant_word_ok;
    always @(*) case (rq_addr[4:2])
        3'd0: grant_word_ok = rq_wdata[31:16] == 16'd0 && rq_wdata[7:1] == 7'd0;
        3'd2, 3'd4: grant_word_ok = rq_wdata[11:0] == 12'd0;
        3'd6: grant_word_ok = rq_wdata[31:20] == 12'd0;
        3'd7: grant_word_ok = rq_wdata[31:21] == 11'd0;
        default: grant_word_ok = 1'b1;
    endcase
    // a valid grant per channel (for the POLICY sequencer bits)
    wire [1:0] g_any = {g_valid[4] || g_valid[5] || g_valid[6] || g_valid[7],
                        g_valid[0] || g_valid[1] || g_valid[2] || g_valid[3]};

    integer k;
    always @(posedge clk125 or negedge rst125_n) begin
        if (!rst125_n) begin
            xs <= X_IDLE; rq_ready <= 1'b0; cp_valid <= 1'b0;
            avm_read <= 1'b0; avm_write <= 1'b0; avm_acc <= 1'b0; stale <= 4'd0;
            r_enable <= 2'b00; r_reset <= 2'b00; r_eng_reset <= 1'b0; r_msi_en <= 2'b00;
            r_evt_vec <= 5'd0; r_evt_en <= 1'b0;
            for (k = 0; k < 2; k = k + 1) begin
                r_sq_base[k] <= 64'd0; r_cq_base[k] <= 64'd0; r_sq_log2[k] <= 4'd0; r_cq_log2[k] <= 4'd0;
                r_msi_vec[k] <= 5'd0; r_sq_tail[k] <= 16'd0; r_cq_head[k] <= 16'd0;
            end
            n_dropped <= 16'd0; n_ca <= 16'd0; n_timeout <= 16'd0;
            r_role_batch <= 8'd4; r_c2h_batch <= 8'd4;
            r_pol_en <= 1'b0; r_pf <= 2'b00; r_batch <= 8'd4; r_idle <= 8'd8; n_ext_rej <= 16'd0;
            r_seq <= 2'b00; r_tpsel <= 1'b0; r_go <= 8'd0; gw_we <= 1'b0; grb_wait <= 1'b0;
            for (k = 0; k < 8; k = k + 1) begin
                g_valid[k] <= 1'b0; g_ctx[k] <= 8'd0;
            end
            tp_host <= 64'd0; tp_card <= 32'd0; tp_len <= 32'd0; tp_fc <= 32'd0; tp_epoch <= 32'd0;
            tp_job <= 32'd0; tp_seqn <= 32'd0; tp_ctx <= 8'd0; tp_g <= 2'd0; tp_src <= 2'd0; tp_c <= 1'b0;
        end else begin
            if (avm_readdatavalid && stale != 4'd0) stale <= stale - 4'd1;
            gw_we <= 1'b0;
            case (xs)
                X_IDLE: begin
                    rq_ready <= 1'b1;
                    if (rq_valid && rq_ready) begin
                        rq_ready <= 1'b0;
                        q_bar2 <= rq_bar2; q_addr <= {rq_addr[RQ_ADDR_BITS-1:2], 2'b00};
                        cur_addr <= {rq_addr[RQ_ADDR_BITS-1:2], 2'b00};
                        q_len <= rq_len; q_fbe <= rq_first_be; q_lbe <= rq_last_be; q_ctx <= rq_ctx;
                        q_i <= 5'd0; q_ca <= !rq_write && rq_len == 5'd0;
                        for (k = 0; k < 16; k = k + 1) data[k] <= 32'd0;
                        if (rq_write) begin
                            if (rq_len != 5'd1 || rq_first_be != 4'hf) begin
                                n_dropped <= n_dropped + 16'd1;
                                xs <= X_IDLE;
                            end else if (!rq_bar2) begin
                                avm_address <= {rq_addr[RQ_ADDR_BITS-1:2], 2'b00};
                                avm_writedata <= rq_wdata; avm_write <= 1'b1; avm_cnt <= 8'd0;
                                xs <= X_AVW;
                            end else begin
                                // BAR2 register write
                                if (rq_addr[RQ_ADDR_BITS-1:2] == 27) begin   // 0x06c EVENT_MSI
                                    if ((rq_wdata & ~32'h0000_011f) == 32'd0 && (!rq_wdata[8] || rq_wdata[4:0] < 5'd4)) begin
                                        r_evt_vec <= rq_wdata[4:0]; r_evt_en <= rq_wdata[8];
                                    end else n_dropped <= n_dropped + 16'd1;
                                end else if (rq_addr[RQ_ADDR_BITS-1:2] == 4) begin
                                    r_enable <= rq_wdata[1:0];
                                    r_reset <= rq_wdata[9:8];
                                    r_eng_reset <= rq_wdata[16];
                                    for (k = 0; k < 2; k = k + 1)
                                        if (rq_wdata[8 + k] || rq_wdata[16]) begin
                                            r_sq_tail[k] <= 16'd0; r_cq_head[k] <= 16'd0;
                                        end
                                end else if (ext_window) begin
                                    case (rq_addr[7:2])
                                        6'h04: if (ext_write_ok && (rq_wdata & ~32'h0013_0301) == 32'd0
                                                   && (rq_wdata[17:16] & ~g_any) == 2'b00) begin
                                                   r_pol_en <= rq_wdata[0]; r_pf <= rq_wdata[9:8];
                                                   r_seq <= rq_wdata[17:16]; r_tpsel <= rq_wdata[20];
                                               end
                                               else n_ext_rej <= n_ext_rej + 16'd1;
                                        6'h05: if (ext_write_ok && rq_wdata[31:8] == 24'd0 && rq_wdata[7:0] != 8'd0
                                                   && rq_wdata[7:0] <= 8'd128) begin r_batch <= rq_wdata[7:0]; r_c2h_batch <= rq_wdata[7:0]; end
                                               else n_ext_rej <= n_ext_rej + 16'd1;
                                        6'h0a, 6'h0b: if (ext_write_ok && rq_wdata >= 1 && rq_wdata <= 128) begin
                                            if (rq_addr[7:2] == 6'h0a) r_role_batch <= rq_wdata[7:0];
                                            else r_c2h_batch <= rq_wdata[7:0];
                                        end else n_ext_rej <= n_ext_rej + 16'd1;
                                        6'h06: if (ext_write_ok && rq_wdata[31:8] == 24'd0) r_idle <= rq_wdata[7:0];
                                               else n_ext_rej <= n_ext_rej + 16'd1;
                                        default: n_ext_rej <= n_ext_rej + 16'd1;
                                    endcase
                                end else if (grant_window) begin
                                    if (!grant_write_ok) n_ext_rej <= n_ext_rej + 16'd1;
                                    else if (grant_word_ok) begin
                                        gw_we <= 1'b1; gw_a <= rq_addr[7:2]; gw_d <= rq_wdata;
                                        if (rq_addr[4:2] == 3'd0) begin g_valid[gsel] <= rq_wdata[0]; g_ctx[gsel] <= rq_wdata[15:8]; end
                                    end else n_ext_rej <= n_ext_rej + 16'd1;
                                end else if (tp_window) begin
                                    case (rq_addr[5:2])
                                        4'h0: tp_host[31:0] <= rq_wdata;
                                        4'h1: tp_host[63:32] <= rq_wdata;
                                        4'h2: tp_card <= rq_wdata;
                                        4'h3: tp_len <= rq_wdata;
                                        4'h4: tp_fc <= rq_wdata;
                                        4'h5: begin tp_ctx <= rq_wdata[7:0]; tp_g <= rq_wdata[9:8];
                                                    tp_c <= rq_wdata[12]; tp_src <= rq_wdata[17:16]; end
                                        4'h6: tp_epoch <= rq_wdata;
                                        4'h7: tp_job <= rq_wdata;
                                        4'h8: tp_seqn <= rq_wdata;
                                        4'h9: r_go <= r_go + 8'd1;
                                        default: n_ext_rej <= n_ext_rej + 16'd1;
                                    endcase
                                end else if (chan_window) begin
                                    case (rq_addr[5:2])
                                        // doorbells are ignored while a reset is requested:
                                        // they zeroed at the request and stay so until release
                                        4'h8: if (!r_reset[ch_sel] && !r_eng_reset) r_sq_tail[ch_sel] <= rq_wdata[15:0];
                                              else n_dropped <= n_dropped + 16'd1;
                                        4'h9: if (!r_reset[ch_sel] && !r_eng_reset) r_cq_head[ch_sel] <= rq_wdata[15:0];
                                              else n_dropped <= n_dropped + 16'd1;
                                        default:
                                            if (!cfg_write_ok) n_dropped <= n_dropped + 16'd1;
                                            else case (rq_addr[5:2])
                                                4'h0: r_sq_base[ch_sel][31:0] <= rq_wdata;
                                                4'h1: r_sq_base[ch_sel][63:32] <= rq_wdata;
                                                4'h2: r_sq_log2[ch_sel] <= rq_wdata[3:0];
                                                4'h3: r_cq_base[ch_sel][31:0] <= rq_wdata;
                                                4'h4: r_cq_base[ch_sel][63:32] <= rq_wdata;
                                                4'h5: r_cq_log2[ch_sel] <= rq_wdata[3:0];
                                                4'h6: begin r_msi_vec[ch_sel] <= rq_wdata[4:0]; r_msi_en[ch_sel] <= rq_wdata[8]; end
                                                default: ;
                                            endcase
                                    endcase
                                end
                                xs <= X_IDLE;
                            end
                        end else if (rq_len == 5'd0) begin
                            n_ca <= n_ca + 16'd1;
                            xs <= X_BUILD;
                        end else begin
                            xs <= rq_bar2 ? X_REG : X_AVM;
                            if (!rq_bar2) begin
                                avm_address <= {rq_addr[RQ_ADDR_BITS-1:2], 2'b00};
                                avm_read <= 1'b1; avm_cnt <= 8'd0;
                            end
                        end
                    end
                end
                X_REG: begin
                    // Two cycles per word: the register mux lands in reg_q
                    // (and a grant word in grb_q) before data is written.
                    // reg_read(cur_addr) straight into data[q_i] took ten
                    // logic levels at 125 MHz (fit BRxheS, -0.169 ns).
                    if (!grb_wait) begin
                        grb_wait <= 1'b1;
                        reg_q <= reg_read(cur_addr);
                    end else begin
                        grb_wait <= 1'b0;
                        data[q_i[3:0]] <= cur_addr[RQ_ADDR_BITS-1:8] != 9 ? reg_q
                                          : cur_addr[4:2] == 3'd0 ? {16'd0, grb_q[15:8], 7'd0, g_valid[cur_addr[7:5]]}
                                          : grb_q;
                        q_i <= q_i + 5'd1;
                        cur_addr <= cur_addr + {{(RQ_ADDR_BITS-3){1'b0}}, 3'd4};
                        if (q_i + 5'd1 == q_len) xs <= X_BUILD;
                    end
                end
                X_AVM: begin
                    // One read at a time: command until accepted, then its
                    // data. A response owed to an abandoned read (stale) is
                    // discarded when it finally arrives.
                    avm_cnt <= avm_cnt + 8'd1;
                    if (avm_read && !avm_waitrequest) begin avm_read <= 1'b0; avm_acc <= 1'b1; end
                    if ((avm_acc && avm_readdatavalid && stale == 4'd0) || avm_cnt == 8'(AVM_TIMEOUT)) begin
                        if (avm_acc && avm_readdatavalid && stale == 4'd0) begin
                            data[q_i[3:0]] <= avm_readdata;
                        end else begin
                            data[q_i[3:0]] <= 32'hffff_ffff;
                            n_timeout <= n_timeout + 16'd1;
                            if (avm_acc && stale != 4'hf) stale <= stale + 4'd1;
                        end
                        avm_read <= 1'b0; avm_acc <= 1'b0;
                        q_i <= q_i + 5'd1;
                        cur_addr <= cur_addr + {{(RQ_ADDR_BITS-3){1'b0}}, 3'd4};
                        if (q_i + 5'd1 == q_len) xs <= X_BUILD;
                        else begin
                            avm_address <= cur_addr + {{(RQ_ADDR_BITS-3){1'b0}}, 3'd4};
                            avm_read <= 1'b1; avm_cnt <= 8'd0;
                        end
                    end
                end
                X_AVW: begin
                    avm_cnt <= avm_cnt + 8'd1;
                    if (!avm_waitrequest || avm_cnt == 8'(AVM_TIMEOUT)) begin
                        if (avm_waitrequest) n_timeout <= n_timeout + 16'd1;
                        avm_write <= 1'b0;
                        xs <= X_IDLE;
                    end
                end
                X_BUILD: begin
                    // data is all zero for a Completer Abort (cleared at accept)
                    cbuf <= ({256'd0, data_flat} << (pad ? 128 : 96)) | {672'd0, hdr};
                    c_nb <= n_beats; c_k <= 2'd0; c_last_empty <= last_empty;
                    xs <= X_SEND;
                end
                X_SEND: begin
                    if (!cp_valid || cp_ready) begin
                        if (c_k == c_nb) begin
                            cp_valid <= 1'b0;
                            xs <= X_IDLE;
                        end else begin
                            cp_valid <= 1'b1;
                            cp_beat <= cbuf[256 * c_k +: 256];
                            cp_sop <= c_k == 2'd0;
                            cp_eop <= c_k + 2'd1 == c_nb;
                            cp_empty <= (c_k + 2'd1 == c_nb) ? c_last_empty : 2'd0;
                            cp_nbeats <= c_nb;
                            c_k <= c_k + 2'd1;
                        end
                    end
                end
                default: xs <= X_IDLE;
            endcase
        end
    end
    // ------------------------------------------------------------ platform event MSI (125)
    // One request per rising edge of (pending AND enable); the toggle and the
    // vector it carries cross to the edge (goblindma_edge: evt_s1..).
    reg  evt_lvl_q;
    wire evt_lvl = platform_event && r_evt_en;
    always @(posedge clk125 or negedge rst125_n) begin
        if (!rst125_n) begin
            evt_lvl_q <= 1'b0; evt_toggle <= 1'b0; evt_vec <= 5'd0; n_evt <= 8'd0;
        end else begin
            evt_lvl_q <= evt_lvl;
            if (evt_lvl && !evt_lvl_q) begin
                evt_toggle <= ~evt_toggle;
                evt_vec <= r_evt_vec;
                n_evt <= n_evt + 8'd1;
            end
        end
    end
endmodule
`default_nettype wire

`default_nettype none
`timescale 1ns/1ps
// Video DMA edge: the thin 250 MHz layer next to the Stratix V HIP
// (Avalon-ST 256, one packet per cycle). docs/GOBLINDMA_SPEC.md,
// docs/GOBLINDMA_REVIEW.md section 2, docs/GOBLINDMA_EDGE.md.
//
// The edge holds no policy. Scheduling, tag allocation and admission against
// the completion buffer (F3), timeouts, quarantine (F4), progress checks (F7)
// and 4 GiB/4 KiB decisions are in the 200 MHz engine; register decode and
// completion formatting are in the 125 MHz control domain.
//
// Every clock crossing of the DMA is in this module, so one SDC scope covers
// them: async_fifo for streams, word_mirror_cdc for quasi-static words, a
// two-flop synchroniser for edge_idle.
module goblindma_edge #(
    parameter bit     CPL_PAD_DW3 = 1'b1,  // completion payload at DW4 (F6)
    parameter integer RQ_ADDR_BITS = 16,   // BAR byte offset bits passed to control
    parameter integer MSI_VECTORS = 4,
    parameter integer RQ_W = 2 + (RQ_ADDR_BITS - 2) + 5 + 8 + 32 + 29
) (
    // ---- HIP, 250 MHz ----
    input  wire          clk250,
    input  wire          rst250_n,
    input  wire [255:0]  rx_st_data,
    input  wire          rx_st_sop,
    input  wire          rx_st_eop,
    input  wire          rx_st_valid,
    input  wire          rx_st_err,
    input  wire [1:0]    rx_st_empty,
    input  wire [7:0]    rx_st_bar,
    output wire          rx_st_ready,
    output wire          rx_st_mask,
    output wire [255:0]  tx_st_data,
    output wire          tx_st_sop,
    output wire          tx_st_eop,
    output wire          tx_st_valid,
    output wire          tx_st_err,
    output wire [1:0]    tx_st_empty,
    input  wire          tx_st_ready,
    input  wire [3:0]    tl_cfg_add,
    input  wire [31:0]   tl_cfg_ctl,
    input  wire [11:0]   tx_cred_datafcp,
    input  wire [11:0]   tx_cred_datafcnp,
    input  wire [11:0]   tx_cred_datafccp,
    input  wire [7:0]    tx_cred_hdrfcp,
    input  wire [7:0]    tx_cred_hdrfcnp,
    input  wire [7:0]    tx_cred_hdrfccp,
    input  wire [5:0]    tx_cred_fchipcons,
    input  wire [5:0]    tx_cred_fcinfinite,
    input  wire [7:0]    ko_cpl_spc_header,
    input  wire [11:0]   ko_cpl_spc_data,
    input  wire          rxfc_cplbuf_ovf,
    output wire          cpl_pending,
    output wire          app_msi_req,
    input  wire          app_msi_ack,
    output wire [4:0]    app_msi_num,

    // ---- engine, 200 MHz ----
    input  wire          clk200,
    input  wire          rst200_n,
    input  wire          rd_valid,
    output wire          rd_ready,
    input  wire [61:0]   rd_addr,
    input  wire          rd_is64,
    input  wire [4:0]    rd_tag,
    input  wire [4:0]    rd_rows,      // 1..16 rows of 32 B
    input  wire          wd_valid,     // payload rows (any order relative to the header)
    output wire          wd_ready,
    input  wire [255:0]  wd_row,
    input  wire          wh_valid,
    output wire          wh_ready,
    input  wire [61:0]   wh_addr,
    input  wire          wh_is64,
    input  wire [4:0]    wh_rows,      // 1..16; ignored for half
    input  wire          wh_half,      // 16 B payload in wd_row[127:0] (CQ entry)
    input  wire          wh_msi,
    input  wire [4:0]    wh_msi_num,
    output wire          ev_valid,
    input  wire          ev_ready,
    output wire [4:0]    ev_tag,
    output wire [3:0]    ev_first_row,
    output wire [4:0]    ev_rows,      // 0 for an error completion
    output wire          ev_last,
    output wire [2:0]    ev_error,     // 0 ok, 1 UR, 2 CA, 3 poisoned, 4 malformed
    input  wire          rr_en,
    input  wire [8:0]    rr_addr,      // {tag, row}
    output wire [255:0]  rr_data,      // 2 clocks after rr_en
    input  wire          kill_valid,
    output wire          kill_ready,
    input  wire [4:0]    kill_tag,
    output wire          edge_idle,
    output wire [15:0]   posted_sent,      // clk200: posted packets on tx_st (mirrored, may lag)
    output wire [2:0]    cfg_mps,
    output wire [2:0]    cfg_mrrs,
    output wire          cfg_bme,
    output wire [7:0]    cpl_spc_header,
    output wire [11:0]   cpl_spc_data,

    // ---- control, 125 MHz ----
    input  wire          evt_toggle,       // platform event MSI request toggle (goblindma_ctrl)
    input  wire [4:0]    evt_vec,          // its vector, stable from the toggle to the next
    input  wire          clk125,
    input  wire          rst125_n,
    output wire          rq_valid,
    input  wire          rq_ready,
    output wire          rq_bar2,
    output wire          rq_write,
    output wire [RQ_ADDR_BITS-1:0] rq_addr,
    output wire [4:0]    rq_len,       // DW, 1..16; 0 means longer
    output wire [3:0]    rq_first_be,
    output wire [3:0]    rq_last_be,
    output wire [31:0]   rq_wdata,
    output wire [28:0]   rq_ctx,       // {requester ID, tag, TC, attr}
    input  wire          cp_valid,
    output wire          cp_ready,
    input  wire [255:0]  cp_beat,      // fully formed TX beat
    input  wire          cp_sop,
    input  wire          cp_eop,
    input  wire [1:0]    cp_empty,
    input  wire [1:0]    cp_nbeats,    // on the sop beat: beats in this completion (1..3)
    output wire [12:0]   cfg_busdev_125,
    output wire [63:0]   edge_counters,
    output wire [71:0]   cred_snapshot
);
    // ------------------------------------------------------------ config
    wire [12:0] busdev;
    wire [2:0] mps, mrrs;
    wire bme, msi_enable;
    goblindma_edge_cfg cfg (
        .clk(clk250), .rst_n(rst250_n), .tl_cfg_add(tl_cfg_add), .tl_cfg_ctl(tl_cfg_ctl),
        .busdev(busdev), .mps(mps), .mrrs(mrrs), .bme(bme), .msi_enable(msi_enable));

    // ------------------------------------------------------------ RX
    wire [4:0] lookup_tag, lookup_rows;
    wire lookup_armed, done_valid;
    wire [4:0] done_tag;
    wire ram_we;
    wire [8:0] ram_addr;
    wire [255:0] ram_data;
    wire ev_push, ev_wready, rq_push, rq_wready;
    wire [17:0] ev_record;
    wire [6:0] ev_free;
    wire [RQ_W-1:0] rq_record;
    wire [5:0] rq_free;
    wire [7:0] strobes;
    goblindma_edge_rx #(.CPL_PAD_DW3(CPL_PAD_DW3), .RQ_ADDR_BITS(RQ_ADDR_BITS)) rx (
        .clk(clk250), .rst_n(rst250_n),
        .rx_st_data(rx_st_data), .rx_st_sop(rx_st_sop), .rx_st_eop(rx_st_eop),
        .rx_st_valid(rx_st_valid), .rx_st_err(rx_st_err), .rx_st_bar(rx_st_bar),
        .rx_st_ready(rx_st_ready), .rx_st_mask(rx_st_mask),
        .lookup_tag(lookup_tag), .lookup_rows(lookup_rows), .lookup_armed(lookup_armed),
        .done_valid(done_valid), .done_tag(done_tag),
        .ram_we(ram_we), .ram_addr(ram_addr), .ram_data(ram_data),
        .ev_push(ev_push), .ev_record(ev_record), .ev_ready(ev_wready), .ev_free(ev_free),
        .rq_push(rq_push), .rq_record(rq_record), .rq_ready(rq_wready), .rq_free(rq_free),
        .count_strobes(strobes));
    wire unused_rx_empty = ^rx_st_empty;   // the RX path uses header lengths

    // ------------------------------------------------------------ tags
    wire issue_valid;
    wire [4:0] issue_tag, issue_rows;
    wire kill250_valid;
    wire [4:0] kill250_tag;
    wire any_armed;
    goblindma_edge_tagtab tagtab (
        .clk(clk250), .rst_n(rst250_n),
        .issue_valid(issue_valid), .issue_tag(issue_tag), .issue_rows(issue_rows),
        .lookup_tag(lookup_tag), .lookup_rows(lookup_rows), .lookup_armed(lookup_armed),
        .done_valid(done_valid), .done_tag(done_tag),
        .kill_valid(kill250_valid), .kill_tag(kill250_tag), .any_armed(any_armed));
    assign cpl_pending = any_armed;

    // ------------------------------------------------------------ reorder RAM
    goblindma_reorder_ram reorder (
        .wr_clk(clk250), .wr_en(ram_we), .wr_addr(ram_addr), .wr_data(ram_data),
        .rd_clk(clk200), .rd_en(rr_en), .rd_addr(rr_addr), .rd_data(rr_data));

    // ------------------------------------------------------------ crossings
    // The three domain resets must assert together (one asynchronous source)
    // and be released synchronously in their own clocks. async_fifo takes the
    // AND of its two sides; word_mirror_cdc and the idle synchroniser take
    // each side's own reset.
    wire rst_200_250_n = rst200_n & rst250_n;
    wire rst_125_250_n = rst125_n & rst250_n;

    // read requests, 200 -> 250
    wire rd250_valid, rd250_pop;
    wire [72:0] rd250;
    async_fifo #(.WIDTH(73), .DEPTH_LOG2(4), .RAM_STYLE("MLAB")) rd_fifo (
        .reset_n(rst_200_250_n),
        .wr_clk(clk200), .wr_valid(rd_valid), .wr_ready(rd_ready),
        .wr_data({rd_addr, rd_is64, rd_tag, rd_rows}), .wr_free(),
        .rd_clk(clk250), .rd_valid(rd250_valid), .rd_ready(rd250_pop), .rd_data(rd250),
        .rd_written());

    // posted headers, 200 -> 250
    wire wh250_valid, wh250_pop;
    wire [74:0] wh250;
    wire [5:0] wh250_written;
    async_fifo #(.WIDTH(75), .DEPTH_LOG2(5), .RAM_STYLE("MLAB")) wh_fifo (
        .reset_n(rst_200_250_n),
        .wr_clk(clk200), .wr_valid(wh_valid), .wr_ready(wh_ready),
        .wr_data({wh_addr, wh_is64, wh_half, wh_msi, wh_rows, wh_msi_num}), .wr_free(),
        .rd_clk(clk250), .rd_valid(wh250_valid), .rd_ready(wh250_pop), .rd_data(wh250),
        .rd_written(wh250_written));

    // posted rows, 200 -> 250
    wire wd250_valid, wd250_pop;
    wire [255:0] wd250;
    wire [9:0] wd250_written;
    async_fifo #(.WIDTH(256), .DEPTH_LOG2(9), .RAM_STYLE("M20K")) wd_fifo (
        .reset_n(rst_200_250_n),
        .wr_clk(clk200), .wr_valid(wd_valid), .wr_ready(wd_ready), .wr_data(wd_row), .wr_free(),
        .rd_clk(clk250), .rd_valid(wd250_valid), .rd_ready(wd250_pop), .rd_data(wd250),
        .rd_written(wd250_written));

    // completion events, 250 -> 200
    wire [17:0] ev200;
    async_fifo #(.WIDTH(18), .DEPTH_LOG2(6), .RAM_STYLE("MLAB")) ev_fifo (
        .reset_n(rst_200_250_n),
        .wr_clk(clk250), .wr_valid(ev_push), .wr_ready(ev_wready), .wr_data(ev_record), .wr_free(ev_free),
        .rd_clk(clk200), .rd_valid(ev_valid), .rd_ready(ev_ready), .rd_data(ev200),
        .rd_written());
    assign {ev_tag, ev_first_row, ev_rows, ev_last, ev_error} = ev200;

    // tag kills (quarantine), 200 -> 250
    async_fifo #(.WIDTH(5), .DEPTH_LOG2(2), .RAM_STYLE("MLAB")) kill_fifo (
        .reset_n(rst_200_250_n),
        .wr_clk(clk200), .wr_valid(kill_valid), .wr_ready(kill_ready), .wr_data(kill_tag), .wr_free(),
        .rd_clk(clk250), .rd_valid(kill250_valid), .rd_ready(1'b1), .rd_data(kill250_tag),
        .rd_written());

    // host requests, 250 -> 125
    wire [RQ_W-1:0] rq125;
    async_fifo #(.WIDTH(RQ_W), .DEPTH_LOG2(5), .RAM_STYLE("MLAB")) rq_fifo (
        .reset_n(rst_125_250_n),
        .wr_clk(clk250), .wr_valid(rq_push), .wr_ready(rq_wready), .wr_data(rq_record), .wr_free(rq_free),
        .rd_clk(clk125), .rd_valid(rq_valid), .rd_ready(rq_ready), .rd_data(rq125),
        .rd_written());
    assign {rq_bar2, rq_write, rq_addr[RQ_ADDR_BITS-1:2], rq_len, rq_first_be, rq_last_be, rq_wdata, rq_ctx} = rq125;
    assign rq_addr[1:0] = 2'b00;

    // completion beats, 125 -> 250
    wire cp250_valid, cp250_pop;
    wire [261:0] cp250;
    wire [3:0] cp250_written;
    async_fifo #(.WIDTH(262), .DEPTH_LOG2(3), .RAM_STYLE("MLAB")) cp_fifo (
        .reset_n(rst_125_250_n),
        .wr_clk(clk125), .wr_valid(cp_valid), .wr_ready(cp_ready),
        .wr_data({cp_nbeats, cp_sop, cp_eop, cp_empty, cp_beat}), .wr_free(),
        .rd_clk(clk250), .rd_valid(cp250_valid), .rd_ready(cp250_pop), .rd_data(cp250),
        .rd_written(cp250_written));

    // ------------------------------------------------------------ TX
    wire tx_idle, tx_underrun;
    wire [15:0] posted_sent250;
    // Platform event MSI, 125 -> 250: toggle synchroniser (the first stage is
    // cut in goblindma_edge.sdc); the vector is sampled with the detected
    // edge, at least two 250 MHz edges after it settled, and bounded there.
    // Toggles are at least two 125 MHz cycles apart (the level must fall and
    // rise again), longer than the 250 MHz detect, so none is lost and the
    // vector is stable when sampled.
    reg evt_s1, evt_s2, evt_s3, evt_req250;
    reg [4:0] evt_num250;
    always @(posedge clk250 or negedge rst_125_250_n) begin
        if (!rst_125_250_n) begin
            evt_s1 <= 1'b0; evt_s2 <= 1'b0; evt_s3 <= 1'b0; evt_req250 <= 1'b0; evt_num250 <= 5'd0;
        end else begin
            evt_s1 <= evt_toggle; evt_s2 <= evt_s1; evt_s3 <= evt_s2;
            evt_req250 <= evt_s2 ^ evt_s3;
            if (evt_s2 ^ evt_s3) evt_num250 <= evt_vec;
        end
    end
    assign tx_st_err = 1'b0;
    goblindma_edge_tx #(.CP_LOG2(3), .WD_LOG2(9), .MSI_VECTORS(MSI_VECTORS)) tx (
        .clk(clk250), .rst_n(rst250_n),
        .tx_st_data(tx_st_data), .tx_st_sop(tx_st_sop), .tx_st_eop(tx_st_eop),
        .tx_st_valid(tx_st_valid), .tx_st_empty(tx_st_empty), .tx_st_ready(tx_st_ready),
        .cp_valid(cp250_valid), .cp_pop(cp250_pop), .cp_beat(cp250[255:0]),
        .cp_empty(cp250[257:256]), .cp_eop(cp250[258]), .cp_sop(cp250[259]),
        .cp_nbeats(cp250[261:260]), .cp_written(cp250_written),
        .rd_valid(rd250_valid), .rd_pop(rd250_pop), .rd_addr(rd250[72:11]),
        .rd_is64(rd250[10]), .rd_tag(rd250[9:5]), .rd_rows(rd250[4:0]),
        .wh_valid(wh250_valid), .wh_pop(wh250_pop), .wh_addr(wh250[74:13]),
        .wh_is64(wh250[12]), .wh_half(wh250[11]), .wh_msi(wh250[10]),
        .wh_rows(wh250[9:5]), .wh_msi_num(wh250[4:0]), .wh_written(wh250_written),
        .wd_valid(wd250_valid), .wd_pop(wd250_pop), .wd_row(wd250), .wd_written(wd250_written),
        .requester_id({busdev, 3'b000}), .bme(bme), .msi_enable(msi_enable),
        .ev_msi(evt_req250), .ev_msi_num(evt_num250),
        .issue_valid(issue_valid), .issue_tag(issue_tag), .issue_rows(issue_rows),
        .app_msi_req(app_msi_req), .app_msi_ack(app_msi_ack), .app_msi_num(app_msi_num),
        .idle(tx_idle), .underrun(tx_underrun), .posted_sent(posted_sent250));

    // ------------------------------------------------------------ status
    reg [15:0] c_late;
    reg [7:0] c_malformed, c_dropped, c_unknown, c_poisoned, c_rx_err;
    reg s_ev_ovf, s_rq_ovf, s_cplbuf_ovf, s_underrun, cplbuf_ovf_q;
    reg [71:0] cred_q;
    always @(posedge clk250 or negedge rst250_n) begin
        if (!rst250_n) begin
            c_late <= 16'd0;
            {c_malformed, c_dropped, c_unknown, c_poisoned, c_rx_err} <= 40'd0;
            {s_ev_ovf, s_rq_ovf, s_cplbuf_ovf, s_underrun, cplbuf_ovf_q} <= 5'd0;
        end else begin
            c_late <= c_late + {15'd0, strobes[0]};
            c_malformed <= c_malformed + {7'd0, strobes[1]};
            c_dropped <= c_dropped + {7'd0, strobes[2]};
            c_unknown <= c_unknown + {7'd0, strobes[3]};
            c_poisoned <= c_poisoned + {7'd0, strobes[4]};
            c_rx_err <= c_rx_err + {7'd0, strobes[7]};
            s_ev_ovf <= s_ev_ovf | strobes[5];
            s_rq_ovf <= s_rq_ovf | strobes[6];
            cplbuf_ovf_q <= rxfc_cplbuf_ovf;
            s_cplbuf_ovf <= s_cplbuf_ovf | cplbuf_ovf_q;
            s_underrun <= s_underrun | tx_underrun;
        end
    end
    // v1 credit block (F5): a snapshot only, no gate.
    always @(posedge clk250)
        cred_q <= {tx_cred_datafcp, tx_cred_datafcnp, tx_cred_datafccp,
                   tx_cred_hdrfcp, tx_cred_hdrfcnp, tx_cred_hdrfccp,
                   tx_cred_fchipcons, tx_cred_fcinfinite};

    wire [63:0] counters250 = {4'd0, s_underrun, s_cplbuf_ovf, s_rq_ovf, s_ev_ovf,
                               c_rx_err, c_poisoned, c_unknown, c_dropped, c_malformed, c_late};
    word_mirror_cdc #(.WIDTH(64)) counters_mirror (
        .source_clk(clk250), .source_reset_n(rst250_n), .source_word(counters250),
        .source_pending(), .destination_clk(clk125), .destination_reset_n(rst125_n),
        .destination_word(edge_counters));
    word_mirror_cdc #(.WIDTH(72)) cred_mirror (
        .source_clk(clk250), .source_reset_n(rst250_n), .source_word(cred_q),
        .source_pending(), .destination_clk(clk125), .destination_reset_n(rst125_n),
        .destination_word(cred_snapshot));
    word_mirror_cdc #(.WIDTH(16)) posted_mirror (
        .source_clk(clk250), .source_reset_n(rst250_n), .source_word(posted_sent250),
        .source_pending(), .destination_clk(clk200), .destination_reset_n(rst200_n),
        .destination_word(posted_sent));
    word_mirror_cdc #(.WIDTH(13)) busdev_mirror (
        .source_clk(clk250), .source_reset_n(rst250_n), .source_word(busdev),
        .source_pending(), .destination_clk(clk125), .destination_reset_n(rst125_n),
        .destination_word(cfg_busdev_125));
    word_mirror_cdc #(.WIDTH(27)) cfg_mirror (
        .source_clk(clk250), .source_reset_n(rst250_n),
        .source_word({mps, mrrs, bme, ko_cpl_spc_header, ko_cpl_spc_data}),
        .source_pending(), .destination_clk(clk200), .destination_reset_n(rst200_n),
        .destination_word({cfg_mps, cfg_mrrs, cfg_bme, cpl_spc_header, cpl_spc_data}));

    // Idle: TX former and its input FIFOs empty, no MSI pending, no armed
    // tag, no kill in flight. The engine adds its own terms (event FIFO,
    // quarantine) on its side.
    reg idle250;
    always @(posedge clk250 or negedge rst250_n)
        if (!rst250_n) idle250 <= 1'b0;
        else idle250 <= tx_idle && !any_armed && !kill250_valid;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS; -name DONT_MERGE_REGISTER ON; -name PRESERVE_REGISTER ON" *)
    reg idle_s1, idle_s2;
    always @(posedge clk200 or negedge rst200_n)
        if (!rst200_n) begin idle_s1 <= 1'b0; idle_s2 <= 1'b0; end
        else begin idle_s1 <= idle250; idle_s2 <= idle_s1; end
    assign edge_idle = idle_s2;
endmodule
`default_nettype wire

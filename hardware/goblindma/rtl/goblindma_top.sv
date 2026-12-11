`default_nettype none
// Video DMA top: goblindma_core (edge + engine) and goblindma_ctrl (125 MHz register
// block, BAR0 Avalon-MM master, completion builder, control crossing).
// Ports: the HIP Avalon-ST 256 interface, the DDR line port (200 MHz) and
// the BAR0 master. First generated from the two modules' port lists.
// docs/GOBLINDMA_CTRL.md.
// Phase C sequencer input (C3, docs/GOBLINDMA_PHASE_C_DESIGN.md section 5):
// seq_* (offers) and sink_* (records), per channel, 200 MHz. The platform
// ties seq_valid low until a card producer exists. With POLICY[20] the BAR2
// test producer (goblindma_seq_tp) drives both channels' ports instead, and
// the external port sees seq_ready and sink_valid low.
module goblindma_top #(
    parameter bit     CPL_PAD_DW3 = 1'b1,
    parameter integer RQ_ADDR_BITS = 16,
    parameter integer TICK_LOG2 = 10,
    parameter integer TIMEOUT_TICKS = 9766,
    parameter integer AVM_TIMEOUT = 255
) (
    input  wire           clk250,
    input  wire           rst250_n,
    input  wire           clk200,
    input  wire           rst200_n,          // releases synchronously to clk200
    input  wire           clk125,
    input  wire           rst125_n,
    // ---- HIP Avalon-ST 256 (250 MHz)
    input  wire [255:0]   rx_st_data,
    input  wire           rx_st_sop,
    input  wire           rx_st_eop,
    input  wire           rx_st_valid,
    input  wire           rx_st_err,
    input  wire [1:0]     rx_st_empty,
    input  wire [7:0]     rx_st_bar,
    output wire           rx_st_ready,
    output wire           rx_st_mask,
    output wire [255:0]   tx_st_data,
    output wire           tx_st_sop,
    output wire           tx_st_eop,
    output wire           tx_st_valid,
    output wire           tx_st_err,
    output wire [1:0]     tx_st_empty,
    input  wire           tx_st_ready,
    input  wire [3:0]     tl_cfg_add,
    input  wire [31:0]    tl_cfg_ctl,
    input  wire [11:0]    tx_cred_datafcp,
    input  wire [11:0]    tx_cred_datafcnp,
    input  wire [11:0]    tx_cred_datafccp,
    input  wire [7:0]     tx_cred_hdrfcp,
    input  wire [7:0]     tx_cred_hdrfcnp,
    input  wire [7:0]     tx_cred_hdrfccp,
    input  wire [5:0]     tx_cred_fchipcons,
    input  wire [5:0]     tx_cred_fcinfinite,
    input  wire [7:0]     ko_cpl_spc_header,
    input  wire [11:0]    ko_cpl_spc_data,
    input  wire           rxfc_cplbuf_ovf,
    output wire           cpl_pending,
    output wire           app_msi_req,
    input  wire           app_msi_ack,
    output wire [4:0]     app_msi_num,
    // ---- DDR line port (200 MHz)
    output wire ln_role,
    input wire ln_role_refused,
    input wire role_valid,
    input wire role_write,
    input wire role_flush,
    output wire role_ready,
    output wire role_draining,
    output wire role_stall,
    input wire [25:0] role_addr,
    input wire [511:0] role_wdata,
    input wire [63:0] role_be,
    output wire role_rvalid,
    input wire role_rready,
    output wire [511:0] role_rdata,
    output wire [3:0] role_rerr,
    output wire role_wdone,
    output wire role_werr,
    output wire [15:0] role_lookups,
    output wire [15:0] role_refusals,
    output wire           ln_valid,
    input  wire           ln_ready,
    output wire           ln_write,
    output wire [25:0]    ln_addr,
    output wire [511:0]   ln_wdata,
    output wire [63:0]    ln_be,
    input  wire           ln_rvalid,
    output wire           ln_rready,
    input  wire [511:0]   ln_rdata,
    input  wire [3:0]     ln_rerr,
    input  wire           ln_wdone,
    input  wire           ln_werr,
    output wire           ln_flush,          // engine in reset: drop in-flight lines' results
    // ---- Phase C sequencer input (200 MHz), per channel
    input  wire [1:0]     seq_valid,
    output wire [1:0]     seq_ready,
    input  wire [319:0]   seq_desc,          // {cookie, flags, len, card[31:0], host}
    input  wire [211:0]   seq_id,            // {source[1:0], context, epoch, job, sequence}
    input  wire [3:0]     seq_grant,
    output wire [1:0]     sink_valid,
    input  wire [1:0]     sink_ready,
    output wire [271:0]   sink_rec,          // {id, status[2:0], bytes[26:0]}
    input  wire [63:0]    ext_stats,         // clk200: {fast-path stall cycles, lease refusals, lease lookups}
    input  wire [191:0]   ecc_stats,         // clk200: DDR ECC CSR snapshot (ddr_ecc_csr_reader)
    // ---- BAR0 Avalon-MM master to the platform control slaves (125 MHz)
    output wire [RQ_ADDR_BITS-1:0] avm_address,
    output wire           avm_read,
    output wire           avm_write,
    output wire [31:0]    avm_writedata,
    output wire [3:0]     avm_byteenable,
    input  wire [31:0]    avm_readdata,
    input  wire           avm_readdatavalid,
    input  wire           avm_waitrequest,
    // ---- platform event-pending level (125 MHz; platform_control, 0 if unused)
    input  wire           platform_event);
    wire           rq_valid;
    wire           rq_ready;
    wire           rq_bar2;
    wire           rq_write;
    wire [RQ_ADDR_BITS-1:0] rq_addr;
    wire [4:0]     rq_len;
    wire [3:0]     rq_first_be;
    wire [3:0]     rq_last_be;
    wire [31:0]    rq_wdata;
    wire [28:0]    rq_ctx;
    wire           cp_valid;
    wire           cp_ready;
    wire [255:0]   cp_beat;
    wire           cp_sop;
    wire           cp_eop;
    wire [1:0]     cp_empty;
    wire [1:0]     cp_nbeats;
    wire [12:0]    cfg_busdev_125;
    wire [63:0]    edge_counters;
    wire [71:0]    cred_snapshot;
    wire [1:0]     ch_enable;
    wire [1:0]     ch_reset;
    wire [127:0]   ch_sq_base;
    wire [7:0]     ch_sq_log2;
    wire [127:0]   ch_cq_base;
    wire [7:0]     ch_cq_log2;
    wire [1:0]     ch_msi_en;
    wire [9:0]     ch_msi_vec;
    wire [31:0]    ch_sq_tail;
    wire [31:0]    ch_cq_head;
    wire [1:0]     ch_idle;
    wire [5:0]     ch_err_code;
    wire [31:0]    ch_err_cookie;
    wire [31:0]    ch_sq_head;
    wire [31:0]    ch_cq_tail;
    wire [5:0]     tags_quarantined;
    wire [15:0]    stray_events;
    wire           engine_idle;
    wire           eng_reset;
    wire [3:0]     eng_gen;
    wire [7:0]     ch_reset_gen;
    wire [49:0]    ch_fault;
    wire [95:0]    ddr_stats;
    wire [7:0] role_batch, c2h_batch;
    wire [63:0] role_stats;
    wire [18:0]    pol_cfg;
    wire [255:0]   arb_stats;
    wire [191:0]   pf_stats;
    wire [1:0]     seq_en;
    wire           tp_sel;
    wire [3:0]     seq_gaddr;
    wire [371:0]   seq_gq;
    wire [7:0]     tp_go;
    wire           tp_ch;
    wire [159:0]   tp_desc;
    wire [105:0]   tp_id;
    wire [1:0]     tp_grant;
    wire [63:0]    seq_stats;
    wire [15:0]    tp_counts;
    wire [303:0]   sink_view;
    wire [1:0]     e_sq_valid, e_sq_ready, e_sk_valid, e_sk_ready, t_of_valid, t_sk_ready;
    wire [319:0]   e_sq_desc, t_of_desc;
    wire [211:0]   e_sq_id, t_of_id;
    wire [3:0]     e_sq_grant, t_of_grant;
    wire [271:0]   e_sk_rec;
    wire [2:0]     cfg_mps;
    wire [2:0]     cfg_mrrs;
    wire           cfg_bme;
    wire           evt_toggle;
    wire [4:0]     evt_vec;
    wire           engine_rst_n;

    goblindma_core #(.CPL_PAD_DW3(CPL_PAD_DW3), .RQ_ADDR_BITS(RQ_ADDR_BITS),
                .TICK_LOG2(TICK_LOG2), .TIMEOUT_TICKS(TIMEOUT_TICKS)) core (
        .clk250(clk250),
        .rst250_n(rst250_n),
        .rx_st_data(rx_st_data),
        .rx_st_sop(rx_st_sop),
        .rx_st_eop(rx_st_eop),
        .rx_st_valid(rx_st_valid),
        .rx_st_err(rx_st_err),
        .rx_st_empty(rx_st_empty),
        .rx_st_bar(rx_st_bar),
        .rx_st_ready(rx_st_ready),
        .rx_st_mask(rx_st_mask),
        .tx_st_data(tx_st_data),
        .tx_st_sop(tx_st_sop),
        .tx_st_eop(tx_st_eop),
        .tx_st_valid(tx_st_valid),
        .tx_st_err(tx_st_err),
        .tx_st_empty(tx_st_empty),
        .tx_st_ready(tx_st_ready),
        .tl_cfg_add(tl_cfg_add),
        .tl_cfg_ctl(tl_cfg_ctl),
        .tx_cred_datafcp(tx_cred_datafcp),
        .tx_cred_datafcnp(tx_cred_datafcnp),
        .tx_cred_datafccp(tx_cred_datafccp),
        .tx_cred_hdrfcp(tx_cred_hdrfcp),
        .tx_cred_hdrfcnp(tx_cred_hdrfcnp),
        .tx_cred_hdrfccp(tx_cred_hdrfccp),
        .tx_cred_fchipcons(tx_cred_fchipcons),
        .tx_cred_fcinfinite(tx_cred_fcinfinite),
        .ko_cpl_spc_header(ko_cpl_spc_header),
        .ko_cpl_spc_data(ko_cpl_spc_data),
        .rxfc_cplbuf_ovf(rxfc_cplbuf_ovf),
        .cpl_pending(cpl_pending),
        .app_msi_req(app_msi_req),
        .app_msi_ack(app_msi_ack),
        .app_msi_num(app_msi_num),
        .evt_toggle(evt_toggle), .evt_vec(evt_vec),
        .clk200(clk200),
        .rst200_n(rst200_n),
        .rst200_engine_n(engine_rst_n),
        .clk125(clk125),
        .rst125_n(rst125_n),
        .rq_valid(rq_valid),
        .rq_ready(rq_ready),
        .rq_bar2(rq_bar2),
        .rq_write(rq_write),
        .rq_addr(rq_addr),
        .rq_len(rq_len),
        .rq_first_be(rq_first_be),
        .rq_last_be(rq_last_be),
        .rq_wdata(rq_wdata),
        .rq_ctx(rq_ctx),
        .cp_valid(cp_valid),
        .cp_ready(cp_ready),
        .cp_beat(cp_beat),
        .cp_sop(cp_sop),
        .cp_eop(cp_eop),
        .cp_empty(cp_empty),
        .cp_nbeats(cp_nbeats),
        .cfg_busdev_125(cfg_busdev_125),
        .edge_counters(edge_counters),
        .cred_snapshot(cred_snapshot),
        .ch_enable(ch_enable),
        .ch_reset(ch_reset),
        .eng_reset(eng_reset),
        .ch_sq_base(ch_sq_base),
        .ch_sq_log2(ch_sq_log2),
        .ch_cq_base(ch_cq_base),
        .ch_cq_log2(ch_cq_log2),
        .ch_msi_en(ch_msi_en),
        .ch_msi_vec(ch_msi_vec),
        .ch_sq_tail(ch_sq_tail),
        .ch_cq_head(ch_cq_head),
        .ch_idle(ch_idle),
        .ch_err_code(ch_err_code),
        .ch_err_cookie(ch_err_cookie),
        .ch_sq_head(ch_sq_head),
        .ch_cq_tail(ch_cq_tail),
        .tags_quarantined(tags_quarantined),
        .stray_events(stray_events),
        .engine_idle(engine_idle),
        .eng_gen(eng_gen),
        .ch_reset_gen(ch_reset_gen),
        .ch_fault(ch_fault),
        .ddr_stats(ddr_stats),
        .ln_role(ln_role), .ln_role_refused(ln_role_refused),
        .role_valid(role_valid),
        .role_write(role_write),
        .role_flush(role_flush),
        .role_ready(role_ready),
        .role_draining(role_draining),
        .role_stall(role_stall),
        .role_addr(role_addr),
        .role_wdata(role_wdata),
        .role_be(role_be),
        .role_rvalid(role_rvalid),
        .role_rready(role_rready),
        .role_rdata(role_rdata),
        .role_rerr(role_rerr),
        .role_wdone(role_wdone),
        .role_werr(role_werr),
        .role_lookups(role_lookups),
        .role_refusals(role_refusals),
        .role_batch(role_batch), .c2h_batch(c2h_batch), .role_stats(role_stats),
        .pol_cfg(pol_cfg),
        .arb_stats(arb_stats),
        .pf_stats(pf_stats),
        .seq_en(seq_en), .seq_gaddr(seq_gaddr), .seq_gq(seq_gq),
        .sq_valid(e_sq_valid), .sq_ready(e_sq_ready), .sq_desc(e_sq_desc), .sq_id(e_sq_id),
        .sq_grant(e_sq_grant), .sk_valid(e_sk_valid), .sk_ready(e_sk_ready), .sk_rec(e_sk_rec),
        .seq_stats(seq_stats),
        .cfg_mps(cfg_mps),
        .cfg_mrrs(cfg_mrrs),
        .cfg_bme(cfg_bme),
        .ln_valid(ln_valid),
        .ln_ready(ln_ready),
        .ln_write(ln_write),
        .ln_addr(ln_addr),
        .ln_wdata(ln_wdata),
        .ln_be(ln_be),
        .ln_rvalid(ln_rvalid),
        .ln_rready(ln_rready),
        .ln_rdata(ln_rdata),
        .ln_rerr(ln_rerr),
        .ln_wdone(ln_wdone),
        .ln_werr(ln_werr)
    );

    goblindma_ctrl #(.RQ_ADDR_BITS(RQ_ADDR_BITS), .AVM_TIMEOUT(AVM_TIMEOUT)) ctrl (
        .clk125(clk125),
        .rst125_n(rst125_n),
        .rq_valid(rq_valid),
        .rq_ready(rq_ready),
        .rq_bar2(rq_bar2),
        .rq_write(rq_write),
        .rq_addr(rq_addr),
        .rq_len(rq_len),
        .rq_first_be(rq_first_be),
        .rq_last_be(rq_last_be),
        .rq_wdata(rq_wdata),
        .rq_ctx(rq_ctx),
        .cp_valid(cp_valid),
        .cp_ready(cp_ready),
        .cp_beat(cp_beat),
        .cp_sop(cp_sop),
        .cp_eop(cp_eop),
        .cp_empty(cp_empty),
        .cp_nbeats(cp_nbeats),
        .cfg_busdev_125(cfg_busdev_125),
        .edge_counters(edge_counters),
        .cred_snapshot(cred_snapshot),
        .avm_address(avm_address),
        .avm_read(avm_read),
        .avm_write(avm_write),
        .avm_writedata(avm_writedata),
        .avm_byteenable(avm_byteenable),
        .avm_readdata(avm_readdata),
        .avm_readdatavalid(avm_readdatavalid),
        .avm_waitrequest(avm_waitrequest),
        .clk200(clk200),
        .rst200_n(rst200_n),
        .engine_rst_n(engine_rst_n),
        .ch_enable(ch_enable),
        .ch_reset(ch_reset),
        .eng_reset(eng_reset),
        .ch_sq_base(ch_sq_base),
        .ch_sq_log2(ch_sq_log2),
        .ch_cq_base(ch_cq_base),
        .ch_cq_log2(ch_cq_log2),
        .ch_msi_en(ch_msi_en),
        .ch_msi_vec(ch_msi_vec),
        .ch_sq_tail(ch_sq_tail),
        .ch_cq_head(ch_cq_head),
        .ch_idle(ch_idle),
        .ch_err_code(ch_err_code),
        .ch_err_cookie(ch_err_cookie),
        .ch_sq_head(ch_sq_head),
        .ch_cq_tail(ch_cq_tail),
        .tags_quarantined(tags_quarantined),
        .stray_events(stray_events),
        .engine_idle(engine_idle),
        .eng_gen(eng_gen),
        .ch_reset_gen(ch_reset_gen),
        .ch_fault(ch_fault),
        .ddr_stats(ddr_stats),
        .role_batch(role_batch), .c2h_batch(c2h_batch), .role_stats(role_stats),
        .pol_cfg(pol_cfg),
        .arb_stats(arb_stats),
        .pf_stats(pf_stats),
        .seq_en(seq_en), .tp_sel(tp_sel), .seq_gaddr(seq_gaddr), .seq_gq(seq_gq), .tp_go(tp_go), .tp_ch(tp_ch),
        .tp_desc(tp_desc), .tp_id(tp_id), .tp_grant(tp_grant),
        .seq_stats(seq_stats), .tp_counts(tp_counts), .sink_view(sink_view),
        .ext_stats(ext_stats),
        .ecc_stats(ecc_stats),
        .cfg_mps(cfg_mps),
        .cfg_mrrs(cfg_mrrs),
        .cfg_bme(cfg_bme),
        .platform_event(platform_event), .evt_toggle(evt_toggle), .evt_vec(evt_vec)
    );
    // The DDR side (goblindma_ddr_lease) must not hand results of lines issued
    // before an engine reset to the next engine session.
    // ln_flush is a copy of engine_rst_n (same reset, same cycle), not the
    // register itself: engine_rst_n drives ~2,900 reset pins, and its data
    // use here (lease ln_wdone -> channel a_cnt/a_seq) swung from +0.53 to
    // -0.13 ns between fits with where that net was placed (fit R1JGLH).
    (* preserve *) reg flush_n;
    always @(posedge clk200 or negedge rst200_n)
        if (!rst200_n) flush_n <= 1'b0;
        else flush_n <= 1'b1;
    assign ln_flush = !flush_n;

    // ---- sequencer ports: the external producer, or the BAR2 test producer.
    // The selection is quasi-static (POLICY, written only with the channels
    // disabled): a local copy drives the wide port muxes, not the mirror.
    reg tp_sel_r;
    always @(posedge clk200 or negedge engine_rst_n)
        if (!engine_rst_n) tp_sel_r <= 1'b0;
        else tp_sel_r <= tp_sel;
    goblindma_seq_tp tp (
        .clk(clk200), .rst_n(engine_rst_n), .sel(tp_sel_r),
        .ch_reset(ch_reset), .eng_reset(eng_reset),
        .go(tp_go), .tp_ch(tp_ch), .tp_desc(tp_desc), .tp_id(tp_id), .tp_grant(tp_grant),
        .of_valid(t_of_valid), .of_ready(e_sq_ready & {2{tp_sel_r}}), .of_desc(t_of_desc), .of_id(t_of_id),
        .of_grant(t_of_grant), .sk_valid(e_sk_valid), .sk_ready(t_sk_ready), .sk_rec(e_sk_rec),
        .tp_counts(tp_counts), .sink_view(sink_view));
    assign e_sq_valid = tp_sel_r ? t_of_valid : seq_valid;
    assign e_sq_desc = tp_sel_r ? t_of_desc : seq_desc;
    assign e_sq_id = tp_sel_r ? t_of_id : seq_id;
    assign e_sq_grant = tp_sel_r ? t_of_grant : seq_grant;
    assign seq_ready = tp_sel_r ? 2'b00 : e_sq_ready;
    assign e_sk_ready = tp_sel_r ? t_sk_ready : sink_ready;
    assign sink_valid = tp_sel_r ? 2'b00 : e_sk_valid;
    assign sink_rec = e_sk_rec;
endmodule
`default_nettype wire

`timescale 1ns/1ps
`default_nettype none
// A sequencer offer accepted before channel reset must be aborted exactly once,
// and the channel must not acknowledge reset before the registered flush.
module seq_reset_pipeline_tb;
    reg clk = 0, rst_n = 0, reset_req = 0, offer = 0;
    always #5 clk = ~clk;
    wire seq_open, seq_flush, seq_flushed, seq_busy, sl_valid, sl_take;
    wire [255:0] sl_desc;
    wire sk_valid;
    wire [135:0] sk_rec;
    wire quiet;
    goblindma_channel ch (
        .clk(clk), .rst_n(rst_n), .enable(1'b1), .reset_req(reset_req), .eng_req(1'b0),
        .tick(1'b0), .bme(1'b1), .post_wait(1'b0), .sq_base(64'd0), .sq_log2(4'd4),
        .cq_base(64'd0), .cq_log2(4'd4), .msi_en(1'b0), .msi_vec(5'd0),
        .sq_tail(16'd0), .cq_head(16'd0), .read_rows(5'd4), .packet_rows(5'd4), .pf_en(1'b0),
        .seq_open(seq_open), .seq_flush(seq_flush), .seq_flushed(seq_flushed), .seq_busy(seq_busy),
        .sl_valid(sl_valid), .sl_desc(sl_desc), .sl_take(sl_take), .quiet(quiet), .posted_done(1'b1),
        .rq_grant(1'b0), .rq_tag(5'd0), .done_valid(1'b0), .done_tag(5'd0),
        .gone_valid(1'b0), .gone_tag(5'd0), .gone_code(3'd0), .gone_final(1'b0), .starved(1'b0),
        .rr_gnt(1'b0), .rr_dvalid(1'b0), .rr_data(256'd0), .pp_grant(1'b0), .pr_pop(1'b0),
        .ln_ready(1'b0), .ln_rvalid(1'b0), .ln_rdata(512'd0), .ln_rerr(4'd0),
        .ln_wdone(1'b0), .ln_werr(1'b0));
    wire of_ready;
    goblindma_seq_in sin (
        .clk(clk), .rst_n(rst_n), .seq_en(1'b1),
        .g_q({1'b1, 8'd0, 32'd0, 52'd0, 52'd2, 20'd0, 21'd2}),
        .ch_open(seq_open), .flush(seq_flush), .flush_done(seq_flushed), .busy(seq_busy),
        .of_valid(offer), .of_ready(of_ready),
        .of_desc({16'd0,16'd0,32'd256,32'h1000,64'h1000}), .of_id(106'd0), .of_grant(2'd0),
        .sl_valid(sl_valid), .sl_desc(sl_desc), .sl_take(sl_take),
        .rc_valid(1'b0), .rc_status(3'd0), .rc_bytes(27'd0),
        .sk_valid(sk_valid), .sk_ready(1'b1), .sk_rec(sk_rec));
    integer k;
    initial begin
        repeat (3) @(negedge clk);
        rst_n = 1;
        for (k = 0; k < 40 && !of_ready; k = k + 1) @(negedge clk);
        if (!of_ready) $fatal(1, "sequencer never opened");
        offer = 1;
        @(negedge clk);
        offer = 0;
        reset_req = 1;
        for (k = 0; k < 40 && !quiet; k = k + 1) @(negedge clk);
        if (!quiet) $fatal(1, "channel never entered reset");
        if (seq_flush !== 1'b0) $fatal(1, "flush preceded its registered reset stage");
        @(negedge clk);
        if (seq_flush !== 1'b1) $fatal(1, "registered flush failed to follow reset");
        if (!quiet) $fatal(1, "channel acknowledged before flush arrived");
        for (k = 0; k < 40 && !sk_valid; k = k + 1) @(negedge clk);
        if (!sk_valid || sk_rec[29:27] != 3'd6) $fatal(1, "accepted offer did not return abort");
        @(negedge clk);
        for (k = 0; k < 40 && quiet; k = k + 1) @(negedge clk);
        if (quiet) $fatal(1, "channel failed to finish reset");
        $display("SEQ_RESET_PIPELINE_PASS accepted offer aborted after registered flush");
        $finish;
    end
endmodule
`default_nettype wire

`timescale 1ns/1ps
`default_nettype none
// Interleave data-tag completions around a failed prefetch tag. The failure
// must be queued once, in its own registered stage, and unrelated done bits
// must survive on both sides of that update.
module order_events_pipeline_tb;
    reg clk = 0, rst_n = 0, done_valid = 0, gone_valid = 0;
    reg [4:0] done_tag = 0, gone_tag = 0;
    always #5 clk = ~clk;
    goblindma_channel dut (
        .clk(clk), .rst_n(rst_n), .enable(1'b0), .reset_req(1'b0), .eng_req(1'b0),
        .tick(1'b0), .bme(1'b1), .post_wait(1'b0), .sq_base(64'd0), .sq_log2(4'd4),
        .cq_base(64'd0), .cq_log2(4'd4), .msi_en(1'b0), .msi_vec(5'd0),
        .sq_tail(16'd0), .cq_head(16'd0), .read_rows(5'd4), .packet_rows(5'd4), .pf_en(1'b1),
        .seq_flushed(1'b1), .seq_busy(1'b0), .sl_valid(1'b0), .sl_desc(256'd0), .posted_done(1'b1),
        .rq_grant(1'b0), .rq_tag(5'd0), .done_valid(done_valid), .done_tag(done_tag),
        .gone_valid(gone_valid), .gone_tag(gone_tag), .gone_code(3'd2), .gone_final(1'b0), .starved(1'b0),
        .rr_gnt(1'b0), .rr_dvalid(1'b0), .rr_data(256'd0), .pp_grant(1'b0), .pr_pop(1'b0),
        .ln_ready(1'b0), .ln_rvalid(1'b0), .ln_rdata(512'd0), .ln_rerr(4'd0),
        .ln_wdone(1'b0), .ln_werr(1'b0));
    initial begin
        repeat (3) @(negedge clk);
        rst_n = 1;
        force dut.pfs = 3'd2; // a batch with tag 3 is awaiting its result
        force dut.ptag = 5'd3;
        done_valid = 1; done_tag = 5;
        @(negedge clk);
        if (dut.done_bm[5] !== 1'b1 || dut.qw !== 4'd0) $fatal(1, "earlier data completion lost");
        done_valid = 0; gone_valid = 1; gone_tag = 3;
        @(negedge clk);
        if (dut.qw !== 4'd0) $fatal(1, "prefetch error bypassed registered match");
        gone_valid = 0; done_valid = 1; done_tag = 6;
        @(negedge clk);
        if (dut.qw !== 4'd1 || dut.q[0][258:256] !== 3'd2) $fatal(1, "prefetch error not queued once");
        if (dut.done_bm[5] !== 1'b1 || dut.done_bm[6] !== 1'b1 || dut.gone_bm[3] !== 1'b0)
            $fatal(1, "interleaved data-tag accounting corrupted");
        done_valid = 0;
        @(negedge clk);
        if (dut.qw !== 4'd1) $fatal(1, "prefetch error queued twice");
        $display("ORDER_EVENTS_PIPELINE_PASS interleaved done and gone retained");
        $finish;
    end
endmodule
`default_nettype wire

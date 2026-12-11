`timescale 1ns/1ps
`default_nettype none
// Exercise the scan/read collision: the RAM returns an old timestamp in the
// same cycle a tag is re-granted. The new owner must never be quarantined.
module timeout_regrant_tb;
    reg clk = 0;
    reg rst_n = 0;
    always #5 clk = ~clk;
    goblindma_engine #(.TICK_LOG2(1), .TIMEOUT_TICKS(2)) dut (.clk(clk), .rst_n(rst_n),
        .role_valid(1'b0), .role_write(1'b0), .role_flush(1'b0), .role_rready(1'b1),
        .role_addr(26'd0), .role_wdata(512'd0), .role_be(64'd0),
        .role_batch(8'd4), .c2h_batch(8'd4), .ln_role_refused(1'b0),
        .ln_rvalid(1'b0), .ln_wdone(1'b0), .ln_werr(1'b0), .ln_ready(1'b0));
    initial begin
        force dut.scan = 5'd3;
        force dut.now = 16'd100;
        force dut.alloc = 32'h8;
        force dut.waiting = 32'h8;
        force dut.quar = 32'd0;
        force dut.ff_tag = 5'd3;
        force dut.g_any = 1'b0;
        force dut.free_valid = 2'b00;
        force dut.e_valid = 1'b0;
        force dut.ev_gone = 1'b0;
        repeat (2) @(negedge clk);
        rst_n = 1;
        dut.t_time[3] = 16'd0;
        force dut.g_any = 1'b1;
        @(negedge clk);
        force dut.g_any = 1'b0;
        #1;
        if (dut.to_now !== 1'b0) $fatal(1, "stale scan timed out a re-granted tag");
        dut.t_time[3] = 16'd0;
        @(negedge clk);
        #1;
        if (dut.to_now !== 1'b1) $fatal(1, "expired live tag did not time out");
        $display("TIMEOUT_REGRANT_PASS stale sample rejected and live timeout retained");
        $finish;
    end
endmodule
`default_nettype wire

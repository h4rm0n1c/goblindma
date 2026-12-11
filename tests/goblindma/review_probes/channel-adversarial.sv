`timescale 1ns/1ps
module channel_adversarial;
  reg clk=0, rst_n=0, enable=0, reset_req=0;
  reg [15:0] sq_tail=0, cq_head=0;
  always #2.5 clk=~clk;
  vdma_channel #(.C2H(0)) dut (
    .clk(clk), .rst_n(rst_n), .enable(enable), .reset_req(reset_req),
    .sq_base(64'h100000), .sq_log2(4'd3), .cq_base(64'h101000), .cq_log2(4'd3),
    .msi_en(1'b0), .msi_vec(5'd0), .sq_tail(sq_tail), .cq_head(cq_head),
    .read_rows(5'd16), .packet_rows(5'd4), .rq_grant(1'b0), .rq_tag(5'd0),
    .done_valid(1'b0), .done_tag(5'd0), .gone_valid(1'b0), .gone_tag(5'd0),
    .gone_code(3'd0), .starved(1'b0), .rr_gnt(1'b0), .rr_dvalid(1'b0),
    .rr_data(256'd0), .pp_grant(1'b0), .pr_pop(1'b0), .ln_ready(1'b0),
    .ln_rvalid(1'b0), .ln_rdata(512'd0), .ln_rerr(4'd0),
    .ln_wdone(1'b0), .ln_werr(1'b0)
  );
  initial begin
    #1; rst_n=0; #10; rst_n=1; #10;
    // Inspect the actual combinational validator, with a descriptor that
    // crosses the end of the 32-bit DDR address space.
    force dut.desc = {64'd0,16'd42,16'd0,32'd8192,64'hfffff000,64'h200000};
    #1;
    if (dut.d_ok !== 1'b1) $fatal(1,"expected accepted crossing descriptor");
    $display("card end overflow: d_ok=%b for addr=fffff000 len=8192",dut.d_ok);
    release dut.desc;
    // An out-of-range CQ consumer cannot equal a masked next-tail: always space.
    cq_head=16'hffff; #1;
    if (dut.cq_space !== 1'b1) $fatal(1,"expected invalid CQ head accepted");
    $display("invalid CQ head: head=ffff size=8 cq_space=%b",dut.cq_space);
    cq_head=0; enable=1; sq_tail=1;
    repeat(4) @(negedge clk);
    if (dut.state !== 4'd1) $fatal(1,"not stalled in FETCH");
    reset_req=1;
    repeat(100) @(negedge clk);
    if (dut.state !== 4'd1 || dut.rq_valid !== 1'b1)
      $fatal(1,"expected active reset ignored");
    $display("active channel reset: 100 cycles held, state=FETCH rq_valid=1");
    $display("CHANNEL_ADVERSARIAL_REPRO_PASS (unit probes, not PCIe integration)");
    $finish;
  end
endmodule

`timescale 1ns/1ps
`default_nettype none
module fetch_prep_tb;
    reg clk=0, rst_n=0, enable=0, pf_en=0;
    reg [63:0] base=64'h1000;
    reg [15:0] tail=0;
    always #2.5 clk=!clk;
    wire [1:0] valid;
    wire [63:0] addr [0:1];
    wire [4:0] rows [0:1];
    genvar c;
    generate for(c=0;c<2;c=c+1) begin:g
        goblindma_channel #(.C2H(c==1)) dut (
            .clk(clk), .rst_n(rst_n), .enable(enable), .reset_req(1'b0), .eng_req(1'b0),
            .tick(1'b0), .bme(1'b1), .post_wait(1'b0), .sq_base(base), .sq_log2(4'd3),
            .cq_base(64'h100000), .cq_log2(4'd3), .msi_en(1'b0), .msi_vec(5'd0),
            .sq_tail(tail), .cq_head(16'd0), .read_rows(5'd16), .packet_rows(5'd8), .pf_en(pf_en),
            .seq_flushed(1'b1), .seq_busy(1'b0), .sl_valid(1'b0), .sl_desc(256'd0),
            .posted_done(1'b1), .rq_valid(valid[c]), .rq_grant(1'b0), .rq_addr(addr[c]), .rq_rows(rows[c]),
            .rq_tag(5'd0), .done_valid(1'b0), .done_tag(5'd0), .gone_valid(1'b0), .gone_tag(5'd0),
            .gone_code(3'd0), .gone_final(1'b0), .starved(1'b0),
            .rr_gnt(1'b0), .rr_dvalid(1'b0), .rr_data(256'd0), .pp_grant(1'b0), .pr_pop(1'b0),
            .ln_ready(1'b0), .ln_rvalid(1'b0), .ln_rdata(512'd0), .ln_rerr(4'd0),
            .ln_wdone(1'b0), .ln_werr(1'b0));
    end endgenerate
    initial begin
        for(integer pf=0;pf<2;pf=pf+1) begin
            @(negedge clk); rst_n=0; enable=0; tail=0; base=64'h1000; pf_en=1'(pf);
            repeat(4) @(negedge clk); rst_n=1;
            repeat(4) @(negedge clk);
            // Emulate one control-mirror delivery: new base, published work,
            // and enable all become visible together.
            base=64'h123456780000 + 64'(pf)*64'h1000; tail=1; enable=1;
            begin:wait_request
                integer n;
                n=0;
                while(valid!=2'b11 && n<30) begin @(negedge clk); n=n+1; end
                if(valid!=2'b11) $fatal(1,"FETCH_PREP_FAIL no request pf=%0d",pf);
            end
            for(integer ch=0;ch<2;ch=ch+1)
                if(addr[ch]!==base || rows[ch]!==5'd1)
                    $fatal(1,"FETCH_PREP_FAIL ch=%0d pf=%0d addr=%h expected=%h rows=%0d",ch,pf,addr[ch],base,rows[ch]);
        end
        $display("FETCH_PREP_PASS simultaneous config enable tail, both directions, prefetch on/off"); $finish;
    end
endmodule
`default_nettype wire

`timescale 1ns/1ps
`default_nettype none
// The engine's line arbitration unit under simultaneous direction-specific
// DMA and mixed role traffic. DDR and per-owner scoreboards are independent.
module three_line_clients_tb;
    reg clk=0, rst_n=0;
    always #2.5 clk=!clk;
    reg [18:0] cfg;
    reg [7:0] rw, cw;
    reg [1:0] dv=0;
    wire [1:0] dready;
    reg [25:0] da0, da1;
    reg [511:0] dd;
    reg rv=0, write_role=0, flush=0, role_ready_in=1;
    reg [25:0] ra;
    reg [511:0] rdata;
    reg [63:0] rbe;
    wire ready_role, draining, stall;
    wire [1:0] read_valid, done, error;
    wire lv, lw, role_lane;
    reg lr=1;
    wire [25:0] la;
    wire [511:0] ld;
    wire [63:0] be;
    reg mrvalid=0, mwdone=0;
    wire mrready;
    reg [511:0] mrdata;
    wire [63:0] stats;
    wire [7:0] events;
    reg last_dma_direction;
    wire [15:0] lookups, refusals;
    goblindma_line_arbiter dut (
        .clk(clk), .rst_n(rst_n), .pol_cfg(cfg), .role_batch(rw), .c2h_batch(cw),
        .dma_valid(dv), .dma_ready(dready), .dma_addr({da1,da0}), .dma_be(64'hffffffffffffffff), .dma_wdata(dd),
        .role_valid(rv), .role_write(write_role), .role_flush(flush),
        .role_ready(ready_role), .role_draining(draining), .role_stall(stall),
        .role_addr(ra), .role_wdata(rdata), .role_be(rbe),
        .rd_valid(read_valid), .rd_ready({role_ready_in,1'b1}), .wr_done(done), .wr_error(error),
        .ln_valid(lv), .ln_ready(lr), .ln_write(lw), .ln_addr(la), .ln_wdata(ld), .ln_be(be),
        .ln_rvalid(mrvalid), .ln_rready(mrready), .ln_rerr(4'd0), .ln_wdone(mwdone), .ln_werr(1'b0),
        .ln_role(role_lane), .role_refused(1'b0), .role_stats(stats), .role_lookups(lookups),
        .role_refusals(refusals), .events(events));
    reg [511:0] mem [0:2047];
    reg [511:0] reference_mem [0:2047];
    reg [511:0] response_data [0:32767];
    integer response_due [0:32767];
    integer write_due [0:32767];
    integer read_wp, read_rp, write_wp, write_rp;
    reg [511:0] expected_dma [0:32767], expected_role [0:32767];
    integer dw, dr, rwptr, rrptr, expected_dw, expected_dr, expected_rw, expected_rr;
    integer cycle=0, hseq=0, cseq=0, rseq=0;
    integer accepted [0:2];
    integer waiting, max_wait, dma_during_flush, reads_checked, writes_checked;
    reg measure=0, gaps=0, active=0, stop_new=0;
    reg [1:0] dma_accepted;
    reg role_accepted;
    reg [1:0] dma_mask=2'b11;
    reg [31:0] random_state=32'h24a31;
    reg [1:0] role_return_valid;
    reg [511:0] role_return_data [0:1];
    function automatic [511:0] pattern(input integer owner, input integer seqn);
        for(integer b=0;b<64;b=b+1) pattern[8*b+:8]=8'(owner*71+seqn*13+b*3);
    endfunction
    task automatic fail(input string why); $fatal(1,"THREE_LINE_FAIL %s cycle=%0d",why,cycle); endtask
    // A two-cycle role sink models the registered return to the role boundary.
    // The engine-facing contract is ordinary valid/ready, as in pr_shell.
    always @(posedge clk) begin
        if (!rst_n) begin
            cycle=0; read_wp=0; read_rp=0; write_wp=0; write_rp=0;
            dw=0; dr=0; rwptr=0; rrptr=0; expected_dw=0; expected_dr=0; expected_rw=0; expected_rr=0;
            role_return_valid=0; mrvalid=0; mwdone=0; dma_accepted=0; role_accepted=0; last_dma_direction=0;
            reads_checked=0; writes_checked=0; dma_during_flush=0;
        end else begin
            dma_accepted=dv & dready; role_accepted=rv && ready_role;
            cycle=cycle+1;
            if (error!=0) fail("unexpected write error");
            if (read_valid[0]) begin
                if (dr>=dw || mrdata !== expected_dma[dr]) fail("DMA read routing/data");
                dr=dr+1; reads_checked=reads_checked+1;
            end
            if (role_return_valid[1] && !flush) begin
                if (rrptr>=rwptr || role_return_data[1] !== expected_role[rrptr]) fail("role read routing/data");
                rrptr=rrptr+1; reads_checked=reads_checked+1;
            end
            role_return_valid[1]=role_return_valid[0];
            role_return_data[1]=role_return_data[0];
            role_return_valid[0]=read_valid[1] && role_ready_in;
            role_return_data[0]=mrdata;
            if (flush) begin
                role_return_valid=0;
                if (read_valid[1] || done[1]) fail("role response escaped flush discard");
            end
            if (done[0]) begin
                if (expected_dr>=expected_dw) fail("DMA write routing");
                expected_dr=expected_dr+1; writes_checked=writes_checked+1;
            end
            if (done[1]) begin
                if (expected_rr>=expected_rw) fail("role write routing");
                expected_rr=expected_rr+1; writes_checked=writes_checked+1;
            end
            if (mrvalid && mrready) begin read_rp=read_rp+1; end
            if (mwdone) begin write_rp=write_rp+1; end
            if (lv && lr) begin : accept
                integer owner, address;
                owner=role_lane ? 2 : (lw ? 0 : 1);
                address=la;
                if (events[0] !== (owner!=2 && (owner==1)!=last_dma_direction)) fail("legacy DMA direction switch counter");
                if (owner!=2) last_dma_direction=(owner==1);
                if (owner==0) begin
                    if (la!==da0 || ld!==dd || be!==64'hffffffffffffffff) fail("H2C request mux");
                    expected_dw=expected_dw+1; hseq=hseq+1;
                end else if (owner==1) begin
                    if (la!==da1) fail("C2H request mux");
                    expected_dma[dw]=reference_mem[address]; dw=dw+1; cseq=cseq+1;
                end else begin
                    if (la!==ra || lw!==write_role || (lw && (ld!==rdata || be!==rbe))) fail("role request mux");
                    if (!lw) begin expected_role[rwptr]=reference_mem[address]; rwptr=rwptr+1; end
                    else expected_rw=expected_rw+1;
                    rseq=rseq+1;
                end
                if (lw) begin
                    for(integer b=0;b<64;b=b+1) if (be[b]) mem[address][8*b+:8]=ld[8*b+:8];
                    if (owner==0) reference_mem[address]=dd;
                    else for(integer b=0;b<64;b=b+1) if (rbe[b]) reference_mem[address][8*b+:8]=rdata[8*b+:8];
                    if (mem[address]!==reference_mem[address]) fail("DDR write byte compare");
                    write_due[write_wp]=cycle+9; write_wp=write_wp+1;
                end else begin
                    response_data[read_wp]=mem[address]; response_due[read_wp]=cycle+7; read_wp=read_wp+1;
                end
                if (measure) accepted[owner]=accepted[owner]+1;
                if (flush && owner!=2) dma_during_flush=dma_during_flush+1;
            end
            if (rv && !ready_role && !flush) waiting=waiting+1;
            else begin if(waiting>max_wait) max_wait=waiting; waiting=0; end
        end
    end
    always @(negedge clk) if (rst_n) begin
        mrvalid=read_rp<read_wp && response_due[read_rp]<=cycle;
        if (mrvalid) mrdata=response_data[read_rp];
        mwdone=write_rp<write_wp && write_due[write_rp]<=cycle;
        random_state={random_state[30:0],random_state[31]^random_state[21]^random_state[1]^random_state[0]};
        // Random gaps occur between requests; an offered command is held
        // until accepted, including across arbitration/downstream stalls.
        dv[0]=active && dma_mask[0] && ((dv[0] && !dma_accepted[0]) || (!stop_new && (!gaps || random_state[7])));
        dv[1]=active && dma_mask[1] && ((dv[1] && !dma_accepted[1]) || (!stop_new && (!gaps || random_state[3])));
        rv=active && !flush && ((rv && !role_accepted) || (!stop_new && (!gaps || random_state[11])));
        lr=!gaps || random_state[15];
        da0=26'(hseq%256); da1=26'(512+cseq%256); dd=pattern(0,hseq);
        ra=26'(1024+(rseq/2)%256); write_role=!(rseq%2); rdata=pattern(2,rseq/2);
        rbe=64'h5555aaaaaaaa5555;
    end
    task automatic reset_case(input integer hw, input integer cweight, input integer rweight, input bit batching);
        @(negedge clk); rst_n=0; active=0; rv=0; dv=0; flush=0; role_ready_in=1;
        cfg={2'd0,8'd8,8'(hw),batching}; cw=8'(cweight); rw=8'(rweight);
        dma_mask=2'b11; hseq=0;cseq=0;rseq=0; waiting=0;max_wait=0;measure=0;gaps=0;stop_new=0;
        for(integer i=0;i<3;i=i+1) accepted[i]=0;
        for(integer i=0;i<2048;i=i+1) begin mem[i]=pattern(3,i);reference_mem[i]=pattern(3,i); end
        repeat(5) @(negedge clk); rst_n=1; active=1;
    endtask
    task automatic drain_case;
        @(negedge clk); stop_new=1;
        do @(negedge clk); while (dv!=0 || rv);
        active=0;
        repeat(300) @(negedge clk);
        if (dr!=dw || rrptr!=rwptr || expected_dr!=expected_dw || expected_rr!=expected_rw) fail("responses missing at drain");
        if (dut.role_out!=0) fail("role outstanding at drain");
        if (stats[31:0]!=rseq || lookups!=rseq || refusals!=0) fail("role issued-line counters");
    endtask
    task automatic shares(input integer hw, input integer cweight, input integer rweight, input bit batching);
        real total, want, got;
        reset_case(hw,cweight,rweight,batching);
        repeat(100) @(negedge clk);
        measure=1;
        repeat(7200) @(negedge clk);
        measure=0; total=real'(accepted[0]+accepted[1]+accepted[2]);
        for(integer i=0;i<3;i=i+1) begin
            want=real'(i==0?hw:i==1?cweight:rweight)/real'(hw+cweight+rweight);
            got=real'(accepted[i])/total;
            if (got < want*0.9 || got > want*1.1) fail($sformatf("weight share owner=%0d got=%f want=%f",i,got,want));
        end
        // Ready is continuously high; switching and the two DMA batches bound
        // role wait. The two idle-limit intervals allow an owner with gaps.
        if (max_wait>hw+cweight+2*8+4) fail("role wait bound");
        drain_case();
        $display("THREE_LINE_SHARES weights=%0d/%0d/%0d accepted=%0d/%0d/%0d max_role_wait=%0d reads=%0d writes=%0d",hw,cweight,rweight,accepted[0],accepted[1],accepted[2],max_wait,reads_checked,writes_checked);
    endtask
    initial begin
        shares(4,4,4,1); shares(8,8,1,1); shares(1,1,16,1); shares(1,1,1,0);
        // Idle requesters are skipped without reducing the remaining weight.
        reset_case(4,8,4,1); dma_mask=2'b10;
        repeat(100) @(negedge clk); measure=1;
        repeat(3600) @(negedge clk); measure=0;
        if (accepted[0]!=0 || accepted[1]<2350 || accepted[1]>2450 || accepted[2]<1150 || accepted[2]>1250) fail("absent H2C was not skipped with C2H weight intact");
        drain_case();
        // A saturated solo role batch must yield when DMA arrives.
        reset_case(4,4,4,1); dma_mask=0;
        repeat(600) @(negedge clk); dma_mask=2'b11;
        repeat(40) @(negedge clk);
        if (hseq==0 || cseq==0) fail("solo role starved newly offering DMA");
        drain_case();
        $display("THREE_LINE_SKIP_AND_SOLO_PASS");
        reset_case(4,4,4,1); gaps=1;
        repeat(2000) @(negedge clk);
        drain_case();
        $display("THREE_LINE_GAPS_PASS reads=%0d writes=%0d",reads_checked,writes_checked);
        reset_case(4,4,4,1);
        repeat(100) @(negedge clk);
        role_ready_in=0;
        repeat(20) @(negedge clk);
        if (dut.role_out==0) fail("flush stimulus has no outstanding role lines");
        flush=1;
        repeat(200) @(negedge clk);
        if (draining || dut.role_out!=0 || dma_during_flush<20) fail("role flush failed to drain alongside DMA");
        // Old persona's responses are discarded; a new persona starts here.
        rrptr=rwptr; expected_rr=expected_rw; role_return_valid=0;
        flush=0; role_ready_in=1;
        repeat(300) @(negedge clk);
        drain_case();
        $display("THREE_LINE_FLUSH_PASS dma_lines=%0d",dma_during_flush);
        $display("THREE_LINE_CLIENTS_PASS"); $finish;
    end
    initial begin #1000000; fail("watchdog"); end
endmodule
`default_nettype wire

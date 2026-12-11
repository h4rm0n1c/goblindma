`timescale 1ns/1ps
`default_nettype none

// goblindma_ddr_lease against the real page authority, wired as in
// pcie1_inventory_top / catapult_diag_top with CATAPULT_GOBLINDMA:
//   goblindma line port -> goblindma_ddr_lease -> ddr_line_fast_path -> EMIF model,
//   leases from ddr_multi_client_memory_service (CATAPULT_PAGE_ADMISSION +
//   CATAPULT_DDR_LINE_FABRIC), runtime faults to ddr_runtime_fault_manager.
// One clock (AFI), as on the card: the goblindma engine runs on afi_clk.
// Checks:
//   1. whole owned pages stream in and out byte exact; with the lookahead
//      (item B) a sequential stream waits for one lookup, at its first page,
//      and the next pages are asked for while the previous one streams;
//   1c. DMA and role streams interleaved line by line keep separate leases;
//   1d. warm sequential page crossings: no demand lookup, no stall;
//   3b. a refused lookahead answer never lets a line into that page;
//   2. random interleaved reads/writes on three owned pages with random
//      response backpressure, against a golden model;
//   3. foreign and unallocated pages: ln_werr / ln_rerr 6, nothing at the EMIF,
//      and the next owned line still works;
//   4. a refused page that is then allocated works without a generation
//      change (negative answers are not cached);
//   5. retirement mid-stream: page rejected afterwards, other pages re-leased
//      under the new generation;
//   6. credits: 300 reads with the response side stalled; the adapter stops
//      at 256 outstanding and the fast path never sees a full response FIFO;
//   7. exactly one ln_wdone or ln_werr per accepted write;
//   8. flush (goblindma engine reset) with reads and writes in flight: nothing from
//      before the flush reaches the next session, which then works normally;
//   9. a lookahead answer held for a page that is then retired is not used:
//      the page is refused and never reaches the EMIF.
module goblindma_ddr_lease_tb;
    reg aclk = 0;
    always #2.5 aclk = !aclk;        // 200 MHz AFI
    reg reset_n = 0;

    task fail(input string message);
        begin $display("GOBLINDMA_DDR_LEASE_FAIL %s", message); $fatal(1); end
    endtask

    // ---------------- DUT ----------------
    reg          ln_valid = 0, ln_write = 0, ln_role = 0;
    reg          next_role = 0;        // applied with the next line, at the falling edge
    reg  [25:0]  ln_addr = 0;
    reg  [511:0] ln_wdata = 0;
    wire         ln_ready, ln_rvalid, ln_wdone, ln_werr;
    reg          ln_rready = 1;
    wire [511:0] ln_rdata;
    wire [3:0]   ln_rerr;
    wire         d_valid, d_ready, d_write, d_lease_ok;
    wire [31:0]  d_gen;
    wire [19:0]  d_page;
    wire [5:0]   d_line;
    wire [511:0] d_writedata;
    wire [63:0]  d_byteenable;
    wire         dr_valid, dr_ready;
    wire [511:0] dr_readdata;
    wire [3:0]   dr_error;
    wire         d_wc, d_we;
    wire [3:0]   d_wcode;
    wire [15:0]  lookups, refusals, prefetches;
    reg          flush = 0;
    wire         draining;
    goblindma_ddr_lease dut (
        .ln_role(ln_role), .role_refused(),
        .clk(aclk), .reset_n(reset_n), .flush(flush),
        .ln_valid(ln_valid), .ln_ready(ln_ready), .ln_write(ln_write), .ln_addr(ln_addr),
        .ln_wdata(ln_wdata), .ln_be({64{1'b1}}),
        .ln_rvalid(ln_rvalid), .ln_rready(ln_rready), .ln_rdata(ln_rdata), .ln_rerr(ln_rerr),
        .ln_wdone(ln_wdone), .ln_werr(ln_werr),
        .req_valid(d_valid), .req_ready(d_ready), .req_write(d_write),
        .req_lease_ok(d_lease_ok), .req_generation_gray(d_gen), .req_page(d_page),
        .req_line(d_line), .req_writedata(d_writedata), .req_byteenable(d_byteenable),
        .resp_valid(dr_valid), .resp_ready(dr_ready), .resp_readdata(dr_readdata),
        .resp_error(dr_error), .write_complete(d_wc), .write_error(d_we),
        .adm_valid(admission_valid), .adm_ready(admission_ready), .adm_page(admission_page),
        .adm_id(admission_id), .adm_resp_valid(admission_response_valid),
        .adm_resp_id(admission_response_id), .adm_resp_ok(admission_response_ok),
        .adm_resp_generation_gray(admission_response_generation_gray),
        .generation_gray(admission_generation_gray),
        .lookups(lookups), .refusals(refusals), .prefetches(prefetches), .draining(draining));

    `include "ddr_lease_fixture.svh"

    // ---------------- line driver and checkers ----------------
    reg [511:0] shadow [0:1023];
    reg [511:0] expect_q [$];
    reg [3:0] expect_err_q [$];   // 4'he: any outcome allowed (retirement race)
    integer responses = 0, response_errors = 0;
    integer writes_issued = 0, wdone_count = 0, werr_count = 0;
    integer rready_percent = 100;
    integer max_outstanding = 0, outstanding = 0;
    integer held = 0;              // cycles a line is offered and not taken
    integer lease_wait = 0;        // cycles the line in stage A waits for its lease
    always @(posedge aclk) if (reset_n) begin
        if (ln_rvalid && ln_rready) begin
            if (expect_q.size() == 0) fail("unexpected read response");
            if (expect_err_q[0] != 4'he) begin
                if (ln_rerr != expect_err_q[0])
                    fail($sformatf("read error %h expected %h", ln_rerr, expect_err_q[0]));
                if (ln_rerr == 0 && ln_rdata !== expect_q[0]) fail("read data mismatch");
            end
            if (ln_rerr != 0) begin
                response_errors = response_errors + 1;
                if (ln_rdata !== 512'd0) fail("failed read returned data");
            end
            responses = responses + 1;
            void'(expect_q.pop_front()); void'(expect_err_q.pop_front());
        end
        if (ln_wdone && ln_werr) fail("ln_wdone and ln_werr together");
        // Nothing reaches the engine while it is flushed or the adapter drains.
        if ((flush || draining) && (ln_rvalid || ln_wdone || ln_werr))
            fail("response or write report delivered while flushing");
        wdone_count = wdone_count + ln_wdone;
        werr_count = werr_count + ln_werr;
        outstanding = outstanding + (ln_valid && ln_ready && !ln_write) - (ln_rvalid && ln_rready);
        held = held + (ln_valid && !ln_ready);
        lease_wait = lease_wait + (dut.a_valid && !dut.a_lease);
        if (outstanding > max_outstanding) max_outstanding = outstanding;
        ln_rready <= ($urandom % 100) < rready_percent;
    end

    // Drive at the falling edge and decide acceptance there: ln_ready depends
    // only on DUT registers and ln_write, so it is settled half a cycle before
    // the rising edge that takes the line. One line per clock when ready.
    task automatic drive(input bit write, input [19:0] page, input [5:0] l, input [3:0] expect_error);
        begin
            @(negedge aclk);
            ln_valid = 1; ln_write = write; ln_role = next_role; ln_addr = {page, l};
            ln_wdata = {16{$urandom}};
            #0.1;
            while (!ln_ready) begin @(negedge aclk); #0.1; end
            @(posedge aclk);
            if (write) begin
                writes_issued = writes_issued + 1;
                if (expect_error == 0) shadow[{page[3:0], l}] = ln_wdata;
            end else begin
                expect_q.push_back(shadow[{page[3:0], l}]);
                expect_err_q.push_back(expect_error);
            end
        end
    endtask
    task automatic idle;
        begin @(negedge aclk); ln_valid = 0; end
    endtask
    task automatic line(input bit write, input [19:0] page, input [5:0] l, input [3:0] expect_error);
        begin drive(write, page, l, expect_error); idle(); end
    endtask
    task automatic stream(input bit write, input [19:0] page, input integer count,
                          input [3:0] expect_error);
        integer n;
        begin
            for (n = 0; n < count; n = n + 1) drive(write, page, 6'(n), expect_error);
            idle();
        end
    endtask
    task automatic settle;
        integer t;
        begin
            for (t = 0; t < 40000 && (expect_q.size() != 0 ||
                 wdone_count + werr_count != writes_issued); t = t + 1) @(posedge aclk);
            if (expect_q.size() != 0) fail("read responses missing");
            if (wdone_count + werr_count != writes_issued)
                fail($sformatf("write reports %0d+%0d for %0d writes", wdone_count, werr_count, writes_issued));
        end
    endtask

    integer k, t, start, cycles, lk, lw, pf, held_before, werr_before, access_before, errors_before;
    reg [31:0] gen_before;
    reg [19:0] pg;
    initial begin
        for (k = 0; k < 1024; k = k + 1) begin ddr[k] = 0; shadow[k] = 0; end
        for (k = 0; k < 16; k = k + 1) emif_page_access[k] = 0;
        repeat (4) @(posedge aclk);
        // In reset (EMIF not calibrated): nothing may be accepted.
        if (ln_ready) begin $display("FAIL: ln_ready while in reset"); $fatal(1); end
        reset_n = 1;
        wait (map_ready);
        @(negedge aclk); startup_qualified = 1;
        allocate(0, 4'd0);
        allocate(1, 4'd1);
        allocate(1, 4'd2);
        allocate(1, 4'd3);
        @(posedge aclk);

        // ---- 1. whole pages, one lookup each ----
        start = acycle;
        stream(1, 20'd1, 64, 0); stream(1, 20'd2, 64, 0); stream(1, 20'd3, 64, 0);
        stream(0, 20'd1, 64, 0); stream(0, 20'd2, 64, 0); stream(0, 20'd3, 64, 0);
        settle();
        cycles = acycle - start;
        if (werr_count != 0 || response_errors != 0) fail("owned-page stream failed");
        // One demand lookup per direction (pages 1); pages 2-3 and the
        // (unallocated, refused) page 4 are asked for ahead.
        if (lookups != 2) fail($sformatf("%0d demand lookups for 2 sequential streams, expected 2", lookups));
        if (prefetches != 6) fail($sformatf("%0d lookahead queries, expected 6", prefetches));
        if (refusals != 0) fail("a lookahead refusal was counted as a line refusal");
        for (k = 1; k < 4; k = k + 1)
            for (t = 0; t < 64; t = t + 1)
                if (ddr[{4'(k), 6'(t)}] !== shadow[{4'(k), 6'(t)}]) fail("DDR contents");
        $display("GOBLINDMA_DDR_LEASE_STREAM_PASS lines=384 cycles=%0d lookups=%0d prefetches=%0d",
                 cycles, lookups, prefetches);

        // ---- 1b. engine pattern: H2C writes and C2H reads alternate per line ----
        lk = lookups;
        for (k = 0; k < 64; k = k + 1) begin
            drive(1, 20'd2, 6'(k), 0);
            drive(0, 20'd1, 6'(k), 0);
        end
        idle();
        settle();
        if (lookups - lk != 2) fail($sformatf("%0d lookups for interleaved H2C/C2H pages, expected 2", lookups - lk));
        $display("GOBLINDMA_DDR_LEASE_INTERLEAVE_PASS lines=128 lookups=%0d", lookups - lk);

        // ---- 1c. DMA and role reads interleaved: one lease each ----
        lk = lookups;
        for (k = 0; k < 64; k = k + 1) begin
            next_role = 0; drive(0, 20'd3, 6'(k), 0);
            next_role = 1; drive(0, 20'd1, 6'(k), 0);
        end
        idle(); next_role = 0;
        settle();
        if (lookups - lk != 2) fail($sformatf("%0d lookups for interleaved DMA/role pages, expected 2", lookups - lk));
        $display("GOBLINDMA_DDR_LEASE_ROLE_INTERLEAVE_PASS lines=128 lookups=%0d", lookups - lk);

        // ---- 1d. warm sequential crossings: no demand lookup, no stall ----
        stream(1, 20'd1, 64, 0);                  // write stream on page 1, page 2 asked ahead
        settle();
        lk = lookups; held_before = held; lw = lease_wait; start = acycle;
        stream(1, 20'd2, 64, 0); stream(1, 20'd3, 64, 0);
        settle();
        if (lookups - lk != 0) fail($sformatf("%0d demand lookups across warm page crossings", lookups - lk));
        if (lease_wait - lw != 0) fail($sformatf("lines waited %0d cycles for leases across warm page crossings", lease_wait - lw));
        $display("GOBLINDMA_DDR_LEASE_LOOKAHEAD_PASS lines=128 cycles=%0d lookups=0 lease_wait=0 held=%0d (fast path)",
                 acycle - start, held - held_before);

        // ---- 2. random interleaved traffic with response backpressure ----
        rready_percent = 60;
        lk = lookups;
        for (k = 0; k < 2000; k = k + 1) begin
            pg = 20'd1 + ($urandom % 3);
            if (($urandom % 4) == 0) line($urandom % 2, pg, $urandom, 0);
            else stream($urandom % 2, pg, 1 + $urandom % 8, 0);
        end
        settle();
        rready_percent = 100;
        if (werr_count != 0 || response_errors != 0) fail("random traffic failed");
        $display("GOBLINDMA_DDR_LEASE_RANDOM_PASS ops=2000 responses=%0d lookups=%0d max_outstanding=%0d",
                 responses, lookups - lk, max_outstanding);

        // ---- 3. foreign and unallocated pages ----
        access_before = emif_page_access[0] + emif_page_access[9];
        werr_before = werr_count;
        line(1, 20'd0, 6'd5, 4'd6);               // client 0's page
        line(0, 20'd0, 6'd5, 4'd6);
        line(1, 20'd9, 6'd0, 4'd6);               // above the frontier
        line(0, 20'd9, 6'd0, 4'd6);
        line(0, 20'd1, 6'd7, 4'd0);               // owned page still fine
        settle();
        if (werr_count - werr_before != 2) fail("foreign/unallocated writes not refused");
        if (emif_page_access[0] + emif_page_access[9] != access_before)
            fail("refused page reached the EMIF");
        if (refusals != 4) fail($sformatf("refusals %0d expected 4", refusals));
        $display("GOBLINDMA_DDR_LEASE_REJECT_PASS refused_writes=2 refused_reads=2 refusals=%0d", refusals);

        // ---- 3b. sequential stream into an unallocated page ----
        // The write stream on page 3 asks for page 4 ahead and is refused; the
        // refusal must not let page 4's first line through.
        access_before = emif_page_access[4];
        werr_before = werr_count;
        stream(1, 20'd3, 64, 0);
        settle();
        line(1, 20'd4, 6'd0, 4'd6);
        line(0, 20'd4, 6'd0, 4'd6);
        settle();
        if (werr_count - werr_before != 1) fail("write into unallocated page 4 after a refused lookahead not refused");
        if (emif_page_access[4] != access_before) fail("unallocated page reached the EMIF after a refused lookahead");
        if (refusals != 6) fail($sformatf("refusals %0d expected 6", refusals));
        $display("GOBLINDMA_DDR_LEASE_LOOKAHEAD_REFUSED_PASS refused_lookahead_not_used");

        // ---- 4. refused, then allocated: no stale negative ----
        gen_before = admission_generation_gray;
        werr_before = werr_count;
        line(1, 20'd4, 6'd0, 4'd6);
        settle();
        if (werr_count - werr_before != 1) fail("page 4 write before allocation not refused");
        allocate(1, 4'd4);
        if (admission_generation_gray !== gen_before) fail("allocation moved the generation");
        stream(1, 20'd4, 64, 0);
        settle();
        if (werr_count - werr_before != 1)
            fail($sformatf("page 4 writes failed after allocation: %0d (lookups %0d refusals %0d)",
                           werr_count - werr_before - 1, lookups, refusals));
        stream(0, 20'd4, 64, 0);
        settle();
        $display("GOBLINDMA_DDR_LEASE_GRANT_PASS refused_then_granted generation_unchanged");

        // ---- 5. retirement mid-stream ----
        errors_before = response_errors;
        fork
            stream(0, 20'd2, 64, 4'he);
            begin
                repeat (20) @(posedge aclk);
                @(negedge aclk); api_retire_valid = 1; api_retire_page = 4'd2;
                while (!api_retire_ready) @(negedge aclk);
                @(posedge aclk); #0.1;
                @(negedge aclk); api_retire_valid = 0;
            end
        join
        settle();
        for (t = 0; t < 4000 && !retired_pages[2]; t = t + 1) @(posedge aclk);
        if (!retired_pages[2]) fail("page 2 retirement did not complete");
        if (admission_generation_gray === gen_before) fail("retirement did not move the generation");
        lk = lookups;
        access_before = emif_page_access[2];
        line(0, 20'd2, 6'd1, 4'd6);
        stream(0, 20'd1, 16, 0);                  // new generation: re-leased
        settle();
        if (emif_page_access[2] != access_before) fail("retired page reached the EMIF");
        if (lookups - lk != 2) fail($sformatf("%0d lookups after retirement, expected 2", lookups - lk));
        $display("GOBLINDMA_DDR_LEASE_RETIRE_PASS rejected_during=%0d relookup=%0d",
                 response_errors - errors_before - 1, lookups - lk);

        // ---- 6. credits with the response side stalled ----
        rready_percent = 0;
        max_outstanding = 0;
        fork
            begin
                stream(0, 20'd3, 64, 0); stream(0, 20'd3, 64, 0); stream(0, 20'd3, 64, 0);
                stream(0, 20'd3, 64, 0); stream(0, 20'd3, 44, 0);
            end
            begin
                repeat (3000) @(posedge aclk);
                if (outstanding != 256) fail($sformatf("%0d reads outstanding while stalled, expected 256", outstanding));
                rready_percent = 100;
            end
        join
        settle();
        if (max_outstanding != 256) fail($sformatf("max outstanding %0d", max_outstanding));
        $display("GOBLINDMA_DDR_LEASE_CREDIT_PASS reads=300 max_outstanding=%0d", max_outstanding);

        // ---- 8. flush with lines in flight ----
        stream(1, 20'd3, 64, 0);
        settle();
        rready_percent = 30;
        lat_min = 40; lat_max = 90;               // reads still out after the flush
        fork
            begin
                stream(0, 20'd1, 64, 0); stream(1, 20'd3, 64, 0); stream(0, 20'd1, 64, 0);
            end
            begin
                repeat (90) @(posedge aclk);
                #1;
                flush = 1;
                expect_q.delete(); expect_err_q.delete();
                outstanding = 0;
                if (fast.fast_out == 0 && dut.down_writes == 0)
                    fail("flush test: nothing in flight at the flush");
                $display("GOBLINDMA_DDR_LEASE_FLUSH_AT down_reads=%0d down_writes=%0d fifo=%0d",
                         dut.down_reads, dut.down_writes, dut.fifo_count);
                @(posedge aclk);
                #1 flush = 0;
                if (dut.down_reads == 0) fail("flush test: no reads outstanding after the flush");
                // Recount at the edge that ends the drain: the driver cannot
                // have a line accepted before the next rising edge.
                @(negedge draining);
                writes_issued = wdone_count + werr_count;
                if (expect_q.size() != 0) fail("line accepted while draining");
            end
        join
        rready_percent = 100;
        lat_min = 6; lat_max = 30;
        settle();
        stream(1, 20'd3, 64, 0);                  // re-establish page 3 contents
        stream(0, 20'd3, 64, 0); stream(0, 20'd1, 64, 0);
        settle();
        $display("GOBLINDMA_DDR_LEASE_FLUSH_PASS no_stale_responses no_stale_write_reports");

        // ---- 9. lookahead answer for a page retired before it is used ----
        pf = prefetches;
        stream(0, 20'd3, 24, 0);                  // read stream past PF_LINE: page 4 asked ahead
        settle();
        for (t = 0; t < 200 && !dut.nxt_valid[0]; t = t + 1) @(posedge aclk);
        if (prefetches == pf || !dut.nxt_valid[0] || dut.nxt_page[0] != 20'd4)
            fail("test 9: no positive lookahead answer held for page 4");
        @(negedge aclk); api_retire_valid = 1; api_retire_page = 4'd4;
        while (!api_retire_ready) @(negedge aclk);
        @(posedge aclk); #0.1;
        @(negedge aclk); api_retire_valid = 0;
        for (t = 0; t < 4000 && !retired_pages[4]; t = t + 1) @(posedge aclk);
        if (!retired_pages[4]) fail("page 4 retirement did not complete");
        access_before = emif_page_access[4];
        line(0, 20'd4, 6'd0, 4'd6);
        settle();
        if (emif_page_access[4] != access_before) fail("retired page reached the EMIF through a lookahead answer");
        $display("GOBLINDMA_DDR_LEASE_LOOKAHEAD_RETIRE_PASS held_answer_not_used");

        if (wdone_count + werr_count != writes_issued) fail("write report count");
        $display("GOBLINDMA_DDR_LEASE_PASS writes=%0d wdone=%0d werr=%0d responses=%0d lookups=%0d prefetches=%0d",
                 writes_issued, wdone_count, werr_count, responses, lookups, prefetches);
        $finish;
    end

    initial begin
        #8ms;
        fail("watchdog");
    end
endmodule

`default_nettype wire

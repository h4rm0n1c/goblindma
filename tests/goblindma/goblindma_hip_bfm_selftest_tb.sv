`timescale 1ns/1ps
// Self-test of goblindma_hip_bfm before any DUT is built against it.
//
// The RX side of the model drives pcie_sv_if_rx (the separately verified
// reference RX adapter). This bench plays a behavioural endpoint on the TX
// side, written independently of the model:
//  - requester: MRd/MWr to host memory (3DW and 4DW, DW-aligned, any length
//    up to MRRS/MPS, no 4 KiB crossing), credit-limited against ko_cpl_spc;
//    every returned completion is checked for Lower Address, Byte Count,
//    RCB split rule, MPS, address order per tag and data DW for DW;
//  - completer: answers the model's BAR0/BAR2 requests (SC with data for 1 to
//    16 DW, CA without data above), which the model checks.
// Then directed phases: UR injection, withheld tags released late, and one
// deliberate violation per TX check, each of which must raise the model's
// error count by exactly the expected amount.
module goblindma_hip_bfm_selftest_tb;
    parameter int MPS = 256, MRRS = 512, RCB = 64;
    localparam int MAX_OK_DW = 16;
    logic clk = 0, rst = 1;
    always #2 clk = ~clk;

    logic [255:0] rx_st_data, tx_st_data = '0;
    logic rx_st_sop, rx_st_eop, rx_st_valid, rx_st_err, rx_st_ready;
    logic [1:0] rx_st_empty, tx_st_empty = '0;
    logic [7:0] rx_st_bar;
    logic tx_st_sop = 0, tx_st_eop = 0, tx_st_valid = 0, tx_st_ready;
    logic [3:0] tl_cfg_add; logic [31:0] tl_cfg_ctl;
    logic [7:0] ko_h; logic [11:0] ko_d;
    logic app_msi_ack;

    goblindma_hip_bfm #(.MPS_BYTES(MPS), .MRRS_BYTES(MRRS), .RCB_BYTES(RCB),
                   .CHECK_BAR_DATA(1'b1)) bfm (
        .clk, .rst, .rx_st_data, .rx_st_sop, .rx_st_eop, .rx_st_valid, .rx_st_err,
        .rx_st_empty, .rx_st_bar, .rx_st_ready, .rx_st_mask(1'b0),
        .tx_st_data, .tx_st_sop, .tx_st_eop, .tx_st_valid, .tx_st_err(1'b0),
        .tx_st_empty, .tx_st_ready, .tl_cfg_add, .tl_cfg_ctl,
        .ko_cpl_spc_header(ko_h), .ko_cpl_spc_data(ko_d),
        .app_msi_req(1'b0), .app_msi_ack);

    logic [255:0] tlp_data; logic [7:0] tlp_strb; logic [127:0] tlp_hdr;
    logic [2:0] tlp_bar_id; logic tlp_valid, tlp_sop, tlp_eop, tlp_ready = 0;
    pcie_sv_if_rx ref_rx (.clk, .rst, .rx_st_data, .rx_st_sop, .rx_st_eop,
        .rx_st_valid, .rx_st_bar, .rx_st_ready, .tlp_data, .tlp_strb, .tlp_hdr,
        .tlp_bar_id, .tlp_valid, .tlp_sop, .tlp_eop, .tlp_ready);

    int errors = 0;
    task automatic err(input string m); errors++; $display("[%0t] TB ERROR: %s", $time, m); endtask

    // ---------------------------------------------------- host memory view
    logic [31:0] written [longint];
    function automatic logic [31:0] expect_host(input longint dw);
        logic [63:0] x;
        if (written.exists(dw)) return written[dw];
        x = 64'(dw) * 64'h9e3779b97f4a7c15;
        return x[63:32] ^ x[31:0];
    endfunction

    // ------------------------------------------------------------ TX packer
    typedef logic [259:0] txbeat_t;   // {empty, eop, sop, data}
    txbeat_t txq[$];
    bit tx_violate = 0;               // drive one beat ignoring ready
    task automatic send(input logic [31:0] dws[$]);
        logic [31:0] w[$];
        bit four = dws[0][29], data = dws[0][30];
        int h = four ? 4 : 3, n;
        txbeat_t b;
        w.delete();  // clear: the simulator may keep local queues between calls
        for (int i = 0; i < h; i++) w.push_back(dws[i]);
        if (data && (four ? dws[3][2] : !dws[2][2])) w.push_back(32'h0);
        for (int i = h; i < dws.size(); i++) w.push_back(dws[i]);
        n = w.size();
        for (int p = 0; p < n; p += 8) begin
            b = '0;
            for (int i = 0; i < 8 && p + i < n; i++) b[32*i +: 32] = w[p + i];
            b[256] = p == 0; b[257] = p + 8 >= n;
            if (p + 8 >= n) b[259:258] = 2'(4 - (n - p + 1) / 2);
            txq.push_back(b);
        end
    endtask
    logic [2:0] trdy;
    always @(posedge clk) begin : tx_drive
        txbeat_t b;
        trdy <= {trdy[1:0], tx_st_ready};
        tx_st_valid <= 0;
        // tx_violate: send the next beat on a cycle where ready was low.
        if (!rst && txq.size() != 0 && (tx_violate ? !trdy[1] : trdy[1]) && ($urandom % 5 != 0)) begin
            tx_violate = 0;
            b = txq.pop_front();
            tx_st_data <= b[255:0]; tx_st_sop <= b[256]; tx_st_eop <= b[257]; tx_st_empty <= b[259:258];
            tx_st_valid <= 1;
        end
    end

    // ------------------------------------------------------------ requester
    typedef struct { longint base; longint next; int remaining; bit active; bit ignore; logic [2:0] status; } exp_t;
    exp_t rexp [256];
    int cplh_out = 0, cpld_out = 0, reads_done = 0, cpl_count = 0;
    int cplh_of [256], cpld_of [256], ign_count [256];
    logic [31:0] snap [256][1024];      // expected read data at issue time
    bit force_bad_bc = 0;
    logic [7:0] free_tags[$];

    function automatic logic [31:0] dw0(input bit write, input bit four, input int len);
        return {1'b0, write, four, 5'b00000, 14'd0, 10'(len)};
    endfunction
    function automatic logic [31:0] req_dw1(input logic [7:0] tag, input int len);
        return {16'h0100, tag, (len == 1) ? 4'h0 : 4'hf, 4'hf};
    endfunction
    task automatic push_addr(ref logic [31:0] d[$], input longint a);
        if (a >= 64'h1_0000_0000) begin d.push_back(a[63:32]); d.push_back(a[31:0]); end
        else d.push_back(a[31:0]);
    endtask

    task automatic host_read_req(input logic [7:0] tag, input longint a, input int len, input bit ignore);
        logic [31:0] d[$];
        int bytes = 4 * len;
        d.delete();  // clear: the simulator may keep local queues between calls
        d.push_back(dw0(0, a >= 64'h1_0000_0000, len));
        d.push_back(req_dw1(tag, len));
        push_addr(d, a);
        rexp[tag].base = a; rexp[tag].next = a; rexp[tag].remaining = bytes; rexp[tag].active = 1;
        for (int i = 0; i < len && i < 1024; i++) snap[tag][i] = expect_host((a >> 2) + i);
        rexp[tag].ignore = ignore; rexp[tag].status = 0;
        if (ignore) ign_count[tag]++;
        cplh_of[tag] = int'((a + bytes - 1) / 64 - a / 64) + 1;
        cpld_of[tag] = (bytes + 15) / 16;
        cplh_out += cplh_of[tag]; cpld_out += cpld_of[tag];
        send(d);
    endtask
    task automatic host_write(input longint a, input int len);
        logic [31:0] d[$];
        d.delete();  // clear: the simulator may keep local queues between calls
        d.push_back(dw0(1, a >= 64'h1_0000_0000, len));
        d.push_back(req_dw1(8'h00, len));
        push_addr(d, a);
        for (int i = 0; i < len; i++) begin
            logic [31:0] v = $urandom;
            d.push_back(v); written[(a >> 2) + i] = v;
        end
        send(d);
    endtask

    // Random DW-aligned address with len DW inside one 4 KiB page.
    function automatic longint rand_addr(input int len);
        longint page = (($urandom % 2) ? 64'h0000_0012_0000_0000 : 64'h0000_0000_8000_0000)
                       + 64'(($urandom % 64) * 4096);
        int off = 4 * ($urandom % ((4096 - 4 * len) / 4 + 1));
        if ($urandom % 3 == 0) off = off & ~255;    // host-contract aligned case
        return page + off;
    endfunction

    // ---------------------------------------------- completer for BAR reqs
    logic [7:0] bar_mem [2][4096];
    function automatic int bc_of(input int len, input logic [3:0] f, input logic [3:0] l);
        // Independent form: count from the first enabled byte to the last.
        int first = -1, last = -1;
        for (int i = 0; i < 4 * len; i++) begin
            logic [3:0] be = (i / 4 == 0) ? f : (i / 4 == len - 1) ? l : 4'hf;
            if (be[i % 4]) begin if (first < 0) first = i; last = i; end
        end
        return (first < 0) ? 1 : last - first + 1;
    endfunction

    // ---------------------------------------------------- RX reference sink
    logic [127:0] h;
    logic [31:0] payload[$];
    int bar_reqs_seen = 0, msgs_seen = 0;
    always @(posedge clk) begin : rx_sink
        tlp_ready <= ($urandom % 4) != 0;
        if (tlp_valid && tlp_ready) begin
            if (tlp_sop) begin h = tlp_hdr; payload.delete(); end
            for (int i = 0; i < 8; i++) if (tlp_strb[i]) payload.push_back(tlp_data[32*i +: 32]);
            if (tlp_eop) handle_rx(h, tlp_bar_id);
        end
    end

    task automatic handle_rx(input logic [127:0] hh, input logic [2:0] bar_id);
        logic [31:0] d0 = hh[127:96], d1 = hh[95:64], d2 = hh[63:32], d3 = hh[31:0];
        logic [4:0] typ = d0[28:24];
        int len = (d0[9:0] == 0) ? 1024 : int'(d0[9:0]);
        if (typ == 5'b01010) check_completion(d0, d1, d2, len);
        else if (typ == 5'b00000) serve_bar(d0, d1, d2, d3, bar_id, len);
        else msgs_seen++;
    endtask

    task automatic check_completion(input logic [31:0] d0, d1, d2, input int len);
        logic [7:0] tag = d2[15:8];
        logic [2:0] st = d1[15:13];
        int bc = (d1[11:0] == 0) ? 4096 : int'(d1[11:0]);
        int seg;
        cpl_count++;
        if (!rexp[tag].active) begin err($sformatf("completion for idle tag %0d", tag)); return; end
        if (rexp[tag].ignore) begin
            // Deliberately bad requests: only track when each one ends.
            if (st != 0 || d0[30] == 0 || bc <= 4 * len) begin
                ign_count[tag]--;
                cplh_out -= cplh_of[tag]; cpld_out -= cpld_of[tag];
                if (ign_count[tag] == 0) rexp[tag].active = 0;
            end
            return;
        end
        if (st != rexp[tag].status) err($sformatf("tag %0d status %0d, expected %0d", tag, st, rexp[tag].status));
        if (bc != rexp[tag].remaining) err($sformatf("tag %0d byte count %0d, expected %0d", tag, bc, rexp[tag].remaining));
        if (d2[6:0] != rexp[tag].next[6:0]) err($sformatf("tag %0d lower address %h, expected %h", tag, d2[6:0], rexp[tag].next[6:0]));
        if (st != 0) begin
            if (d0[30]) err("UR/CA completion carries data");
            retire(tag); return;
        end
        if (payload.size() != len) err($sformatf("tag %0d payload %0d DW, header says %0d", tag, payload.size(), len));
        seg = 4 * len;
        if (seg > MPS) err($sformatf("completion of %0d B exceeds MPS", seg));
        if (seg < rexp[tag].remaining && ((rexp[tag].next + seg) % RCB) != 0)
            err($sformatf("tag %0d split ends at %h, not on an RCB boundary", tag, rexp[tag].next + seg));
        for (int i = 0; i < len && i < payload.size(); i++) begin
            int k = int'((rexp[tag].next - rexp[tag].base) >> 2) + i;
            if (payload[i] !== snap[tag][k])
                err($sformatf("tag %0d data DW %0d: %h, expected %h", tag, k, payload[i], snap[tag][k]));
        end
        rexp[tag].next += seg; rexp[tag].remaining -= seg;
        if (rexp[tag].remaining <= 0) retire(tag);
    endtask
    task automatic retire(input logic [7:0] tag);
        rexp[tag].active = 0; reads_done++;
        cplh_out -= cplh_of[tag]; cpld_out -= cpld_of[tag];
        if (tag < 32) free_tags.push_back(tag);
    endtask

    task automatic serve_bar(input logic [31:0] d0, d1, d2, d3, input logic [2:0] bar_id, input int len);
        bit four = d0[29], wr = d0[30];
        logic [31:0] lo = four ? d3 : d2;
        int off = int'(lo[11:0]);
        bit b2 = bar_id == 3'd2;
        logic [3:0] f = d1[3:0], l = d1[7:4];
        logic [31:0] c[$];
        c.delete();  // clear: the simulator may keep local queues between calls
        bar_reqs_seen++;
        if (bar_id != 0 && bar_id != 2) err($sformatf("BAR request with bar id %0d", bar_id));
        if (wr) begin
            if (len <= MAX_OK_DW)
                for (int i = 0; i < len; i++) for (int b = 0; b < 4; b++) begin
                    logic [3:0] be = (i == 0) ? f : (i == len - 1) ? l : 4'hf;
                    if (be[b] && off + 4*i + b < 4096) bar_mem[b2][off + 4*i + b] = payload[i][8*b +: 8];
                end
            return;
        end
        if (len > MAX_OK_DW) begin
            c.push_back({3'b000, 5'b01010, 14'd0, 10'd0});
            c.push_back({16'h0100, 3'b100, 1'b0, 12'd0});
            c.push_back({d1[31:16], d1[15:8], 1'b0, lo[6:2], 2'b00});
        end else begin
            int fb = f[0] ? 0 : f[1] ? 1 : f[2] ? 2 : f[3] ? 3 : 0;
            c.push_back({3'b010, 5'b01010, 14'd0, 10'(len)});
            c.push_back({16'h0100, 3'b000, 1'b0, 12'(bc_of(len, f, len == 1 ? 4'h0 : l) + int'(force_bad_bc))});
            c.push_back({d1[31:16], d1[15:8], 1'b0, lo[6:2], 2'(fb)});
            for (int i = 0; i < len; i++) begin
                logic [31:0] v;
                for (int b = 0; b < 4; b++) v[8*b +: 8] = (off + 4*i + b < 4096) ? bar_mem[b2][off + 4*i + b] : 8'h00;
                c.push_back(v);
            end
        end
        send(c);
    endtask

    // ------------------------------------------------------------ sequence
    task automatic wait_cycles(input int n); repeat (n) @(posedge clk); endtask
    task automatic wait_quiet();
        int t = 0;
        while (!(bfm.quiet() && txq.size() == 0 && !tlp_valid && cplh_out == 0) && t < 200000) begin
            @(posedge clk); t++;
        end
        if (t >= 200000) err("did not go quiet");
        wait_cycles(20);
    endtask
    task automatic expect_errors(input int base, input int n, input string what);
        if (bfm.errors - base != n) err($sformatf("%s: model raised %0d errors, expected %0d", what, bfm.errors - base, n));
        else $display("negative check ok: %s", what);
    endtask

    int n_reads = 0, n_writes = 0, n_bar = 0;
    initial begin
        int e0;
        for (int b = 0; b < 2; b++) for (int i = 0; i < 4096; i++) begin
            bar_mem[b][i] = 8'h00; bfm.bar_shadow[b][i] = 8'h00;
        end
        for (int t = 0; t < 32; t++) free_tags.push_back(8'(t));
        wait_cycles(10); rst = 0; wait_cycles(10);

        // Phase 1: random traffic in both directions.
        for (int k = 0; k < 3000; k++) begin
            int r = $urandom % 10;
            if (r < 5) begin
                int len = 1 + ($urandom % (MRRS / 4));
                longint a = rand_addr(len);
                int segs = int'((a + 4*len - 1) / 64 - a / 64) + 1;
                while (free_tags.size() == 0 || cplh_out + segs > 195 || cpld_out + (4*len + 15) / 16 > 773)
                    @(posedge clk);
                begin
                    logic [7:0] tag = free_tags.pop_front();
                    host_read_req(tag, a, len, 0);
                end
                n_reads++;
            end else if (r < 8) begin
                int len = 1 + ($urandom % (MPS / 4));
                host_write(rand_addr(len), len);
                n_writes++;
            end else begin
                int len = ($urandom % 4 == 0) ? 17 + ($urandom % 100) : 1 + ($urandom % 16);
                int off = 4 * ($urandom % 960);
                logic [3:0] f = 4'($urandom), l = 4'($urandom);
                if (len > 1 && f == 0) f = 4'h8;
                if (len > 1 && l == 0) l = 4'h1;
                while (bfm.rxq.size() > 16) @(posedge clk);
                if ($urandom % 20 == 0) bfm.misc_request($urandom % 2, ($urandom % 2) ? 0 : 1 + $urandom % 4);
                else bfm.bar_request($urandom % 2, $urandom % 2, off, len, f, l, $urandom % 2, MAX_OK_DW);
                n_bar++;
            end
            while (txq.size() > 64) @(posedge clk);
            if ($urandom % 50 == 0) wait_cycles($urandom % 100);
        end
        wait_quiet();
        if (errors != 0 || bfm.errors != 0) $fatal(1, "random phase failed: tb %0d model %0d", errors, bfm.errors);

        // Phase 2: UR and CA injection.
        bfm.force_status[8'd40] = 3'd1; host_read_req(8'd40, 64'h8000_1000, 64, 0); rexp[40].status = 1;
        bfm.force_status[8'd41] = 3'd4; host_read_req(8'd41, 64'h12_0000_2040, 3, 0); rexp[41].status = 4;
        wait_quiet();

        // Phase 3: withheld tags released late; others must keep flowing.
        bfm.hold_new_reads = 1;
        host_read_req(8'd50, 64'h8000_3000, 128, 0);
        host_read_req(8'd51, 64'h8000_4004, 7, 0);
        while (bfm.outstanding_reads() != 2) @(posedge clk);
        bfm.hold_new_reads = 0;
        for (int i = 0; i < 20; i++) host_read_req(free_tags.pop_front(), rand_addr(16), 16, 0);
        wait_cycles(2000);
        if (!rexp[50].active || !rexp[51].active) err("withheld tag completed while held");
        bfm.withhold_tag(8'd50, 0); bfm.withhold_tag(8'd51, 0);
        wait_quiet();
        if (errors != 0 || bfm.errors != 0) $fatal(1, "directed phases failed: tb %0d model %0d", errors, bfm.errors);

        // Phase 4: every TX check must fire on a deliberate violation.
        e0 = bfm.errors; host_read_req(8'd60, 64'h8000_0ff0, 8, 1); wait_quiet();
        expect_errors(e0, 1, "MRd crossing 4 KiB");
        e0 = bfm.errors; host_read_req(8'd61, 64'h8000_0000, MRRS / 4 + 8, 1); wait_quiet();
        expect_errors(e0, 1, "MRd above MRRS");
        e0 = bfm.errors; host_write(64'h8000_2000, MPS / 4 + 1); wait_quiet();
        expect_errors(e0, 1, "MWr above MPS");
        e0 = bfm.errors;
        begin
            logic [31:0] d[$];
            d.delete();  // clear: the simulator may keep local queues between calls
            d.push_back(dw0(0, 1, 4)); d.push_back(req_dw1(8'd62, 4));
            d.push_back(32'h0); d.push_back(32'h8000_0000);
            rexp[62].next = 64'h8000_0000; rexp[62].remaining = 16; rexp[62].active = 1; rexp[62].ignore = 1;
            cplh_of[62] = 1; cpld_of[62] = 1; cplh_out += 1; cpld_out += 1;
            send(d);
        end
        wait_quiet();
        expect_errors(e0, 1, "4DW header below 4 GiB");
        e0 = bfm.errors; bfm.hold_new_reads = 1;
        host_read_req(8'd63, 64'h8000_5000, 4, 1); host_read_req(8'd63, 64'h8000_6000, 4, 1);
        wait_cycles(200); bfm.hold_new_reads = 0;
        bfm.withhold_tag(8'd63, 0); wait_quiet();
        expect_errors(e0, 1, "tag reused while outstanding");
        e0 = bfm.errors; bfm.hold_new_reads = 1;
        for (int i = 0; i < 26; i++) host_read_req(8'(100 + i), 64'h8000_0000 + 64'(i) * 4096, 128, 1);
        wait_cycles(2000); bfm.hold_new_reads = 0;
        for (int i = 0; i < 26; i++) bfm.withhold_tag(8'(100 + i), 0);
        wait_quiet();
        expect_errors(e0, 2, "completion buffer overcommitted (CplD at 25 and 26 reads)");
        e0 = bfm.errors; tx_violate = 1; host_write(64'h8000_7000, 1); wait_quiet();
        expect_errors(e0, 1, "beat driven without tx_st_ready three cycles earlier");
        e0 = bfm.errors;
        bfm.bar_request(0, 0, 64, 2, 4'hf, 4'h3, 0, MAX_OK_DW);
        // Corrupt the completer: report one byte too many for the next read.
        force_bad_bc = 1; wait_quiet(); force_bad_bc = 0;
        expect_errors(e0, 1, "completion with wrong Byte Count");

        if (errors != 0) $fatal(1, "self-test failed: %0d tb errors", errors);
        $display("GOBLINDMA_HIP_BFM_PASS reads=%0d writes=%0d bar=%0d cpl=%0d bar_cpl=%0d msgs=%0d msi=%0d mps=%0d rcb=%0d negatives=8",
                 n_reads, n_writes, n_bar, cpl_count, bfm.bar_completions, msgs_seen, bfm.msi_count, MPS, RCB);
        $finish;
    end
    initial begin #50000000; $fatal(1, "timeout: tb errors %0d model errors %0d", errors, bfm.errors); end
endmodule

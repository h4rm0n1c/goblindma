`timescale 1ns/1ps
// goblindma_edge against the root-port/HIP model (goblindma_hip_bfm), three clocks:
// HIP 250 MHz, engine 200 MHz, control 125 MHz.
//
// Behavioural engine (200 MHz):
//  - H2C reads: 32 B descriptor fetches and 32 B..512 B data reads, row
//    aligned, below and above 4 GiB, admitted against cpl_spc (F3) with the
//    edge's mirrored values; events checked for the F7 running count; every
//    row read back from the reorder RAM and compared with host memory.
//  - C2H posted stream: data packets of 1..MPS/32 rows and 16 B CQ entries
//    (some with MSI), rows and header pushed in random order; host memory and
//    the host's write order are compared with the push order (F8).
// Behavioural control (125 MHz): executes 1-DW BAR writes, answers reads of
// 1..16 DW with data and longer reads with Completer Abort.
//
// Directed phases after the random one: UR completion, malformed completion
// (Lower Address bit 2 set) followed by the tag's real (late) completions
// after a kill, a plain kill with late delivery, and BME off/on.
module goblindma_edge_tb;
    parameter int MPS = 256, RCB = 64;
    parameter int OPS = 4000;
    localparam int MPS_ROWS = MPS / 32;

    logic clk250 = 0, clk200 = 0, clk125 = 0;
    always #2 clk250 = ~clk250;
    always #2.5 clk200 = ~clk200;
    always #4 clk125 = ~clk125;
    logic rst = 1;
    wire rst_n = !rst;

    // ------------------------------------------------------------ HIP side
    logic [255:0] rx_st_data, tx_st_data;
    logic rx_st_sop, rx_st_eop, rx_st_valid, rx_st_err, rx_st_ready, rx_st_mask;
    logic [1:0] rx_st_empty, tx_st_empty;
    logic [7:0] rx_st_bar;
    logic tx_st_sop, tx_st_eop, tx_st_valid, tx_st_err, tx_st_ready;
    logic [3:0] tl_cfg_add; logic [31:0] tl_cfg_ctl;
    logic [7:0] ko_h; logic [11:0] ko_d;
    logic app_msi_req, app_msi_ack; logic [4:0] app_msi_num;
    logic cpl_pending;

    goblindma_hip_bfm #(.MPS_BYTES(MPS), .MRRS_BYTES(512), .RCB_BYTES(RCB), .CHECK_BAR_DATA(1'b1)) bfm (
        .clk(clk250), .rst, .rx_st_data, .rx_st_sop, .rx_st_eop, .rx_st_valid, .rx_st_err,
        .rx_st_empty, .rx_st_bar, .rx_st_ready, .rx_st_mask,
        .tx_st_data, .tx_st_sop, .tx_st_eop, .tx_st_valid, .tx_st_err,
        .tx_st_empty, .tx_st_ready, .tl_cfg_add, .tl_cfg_ctl,
        .ko_cpl_spc_header(ko_h), .ko_cpl_spc_data(ko_d), .app_msi_req, .app_msi_ack);

    // ------------------------------------------------------------ engine side
    logic rd_valid = 0, rd_ready; logic [61:0] rd_addr; logic rd_is64; logic [4:0] rd_tag, rd_rows;
    logic wd_valid = 0, wd_ready; logic [255:0] wd_row;
    logic wh_valid = 0, wh_ready; logic [61:0] wh_addr; logic wh_is64, wh_half, wh_msi;
    logic [4:0] wh_rows, wh_msi_num;
    logic ev_valid, ev_ready = 0; logic [4:0] ev_tag, ev_rows; logic [3:0] ev_first_row;
    logic ev_last; logic [2:0] ev_error;
    logic rr_en = 0; logic [8:0] rr_addr = 0; logic [255:0] rr_data;
    logic kill_valid = 0, kill_ready; logic [4:0] kill_tag = 0;
    logic edge_idle; logic [2:0] cfg_mps, cfg_mrrs; logic cfg_bme;
    logic [7:0] cpl_spc_header; logic [11:0] cpl_spc_data;
    // ------------------------------------------------------------ control side
    logic rq_valid, rq_ready = 0, rq_bar2, rq_write;
    logic [15:0] rq_addr; logic [4:0] rq_len; logic [3:0] rq_first_be, rq_last_be;
    logic [31:0] rq_wdata; logic [28:0] rq_ctx;
    logic cp_valid = 0, cp_ready; logic [255:0] cp_beat; logic cp_sop, cp_eop;
    logic [1:0] cp_empty, cp_nbeats;
    logic [12:0] cfg_busdev_125; logic [63:0] edge_counters; logic [71:0] cred_snapshot;

    goblindma_edge dut (
        .clk250, .rst250_n(rst_n), .rx_st_data, .rx_st_sop, .rx_st_eop, .rx_st_valid,
        .rx_st_err, .rx_st_empty, .rx_st_bar, .rx_st_ready, .rx_st_mask,
        .tx_st_data, .tx_st_sop, .tx_st_eop, .tx_st_valid, .tx_st_err, .tx_st_empty, .tx_st_ready,
        .tl_cfg_add, .tl_cfg_ctl,
        .tx_cred_datafcp(12'h0), .tx_cred_datafcnp(12'h0), .tx_cred_datafccp(12'h0),
        .tx_cred_hdrfcp(8'h0), .tx_cred_hdrfcnp(8'h0), .tx_cred_hdrfccp(8'h0),
        .tx_cred_fchipcons(6'h0), .tx_cred_fcinfinite(6'h0),
        .ko_cpl_spc_header(ko_h), .ko_cpl_spc_data(ko_d), .rxfc_cplbuf_ovf(1'b0),
        .cpl_pending, .app_msi_req, .app_msi_ack, .app_msi_num,
        .clk200, .rst200_n(rst_n), .rd_valid, .rd_ready, .rd_addr, .rd_is64, .rd_tag, .rd_rows,
        .wd_valid, .wd_ready, .wd_row, .wh_valid, .wh_ready, .wh_addr, .wh_is64, .wh_rows,
        .wh_half, .wh_msi, .wh_msi_num, .ev_valid, .ev_ready, .ev_tag, .ev_first_row, .ev_rows,
        .ev_last, .ev_error, .rr_en, .rr_addr, .rr_data, .kill_valid, .kill_ready, .kill_tag,
        .edge_idle, .cfg_mps, .cfg_mrrs, .cfg_bme, .cpl_spc_header, .cpl_spc_data,
        .clk125, .rst125_n(rst_n), .evt_toggle(1'b0), .evt_vec(5'd0),   // event MSI: system bench phase 15
        .rq_valid, .rq_ready, .rq_bar2, .rq_write, .rq_addr, .rq_len,
        .rq_first_be, .rq_last_be, .rq_wdata, .rq_ctx, .cp_valid, .cp_ready, .cp_beat, .cp_sop,
        .cp_eop, .cp_empty, .cp_nbeats, .cfg_busdev_125, .edge_counters, .cred_snapshot);

    int errors = 0;
    task automatic err(input string m); errors++; $display("[%0t] TB ERROR: %s", $time, m); endtask

    function automatic logic [31:0] pattern(input longint dw);
        logic [63:0] x = 64'(dw) * 64'h9e3779b97f4a7c15;
        return x[63:32] ^ x[31:0];
    endfunction

    // ================================================================ engine
    typedef struct { longint addr; int rows; } rd_op_t;
    rd_op_t rd_ops[$];
    typedef struct { longint addr; int rows; bit half; bit msi; int vec; bit hdr_first; } wr_op_t;
    wr_op_t wr_ops[$];

    // Tag state.
    bit tag_busy [32], tag_quarantined [32], tag_expect_error [32], tag_ignore [32];
    longint tag_addr [32];
    int tag_rows [32], tag_progress [32], tag_reads_left [32], tag_cplh [32], tag_cpld [32];
    bit tag_last_seen [32];
    int cplh_out = 0, cpld_out = 0, reads_done = 0, events = 0, error_events = 0, rows_checked = 0;
    int issue_only_tag = -1;     // directed phases pick the tag

    function automatic int free_tag();
        if (issue_only_tag >= 0) return (tag_busy[issue_only_tag] || tag_quarantined[issue_only_tag]) ? -1 : issue_only_tag;
        for (int t = 0; t < 32; t++) if (!tag_busy[t] && !tag_quarantined[t]) return t;
        return -1;
    endfunction

    always @(posedge clk200) begin : rd_drive
        rd_op_t op;
        int t, segs, cpld;
        if (rst) rd_valid <= 0;
        else begin
            if (rd_valid && rd_ready) rd_valid <= 0;
            if ((!rd_valid || rd_ready) && rd_ops.size() != 0 && cpl_spc_header != 0) begin
                op = rd_ops[0];
                t = free_tag();
                segs = int'((op.addr + 32*op.rows - 1) / 64 - op.addr / 64) + 1;
                cpld = (32 * op.rows + 15) / 16;
                if (t >= 0 && cplh_out + segs <= int'(cpl_spc_header) && cpld_out + cpld <= int'(cpl_spc_data)) begin
                    void'(rd_ops.pop_front());
                    tag_busy[t] = 1; tag_addr[t] = op.addr; tag_rows[t] = op.rows;
                    tag_progress[t] = 0; tag_reads_left[t] = 0; tag_last_seen[t] = 0;
                    tag_cplh[t] = segs; tag_cpld[t] = cpld;
                    cplh_out += segs; cpld_out += cpld;
                    rd_valid <= 1; rd_addr <= op.addr[63:2]; rd_is64 <= op.addr >= 64'h1_0000_0000;
                    rd_tag <= 5'(t); rd_rows <= 5'(op.rows);
                end
            end
        end
    end

    // Events and reorder RAM read-back.
    typedef struct { int tag; int row; bit last_row; } rr_t;
    rr_t rr_q[$];
    rr_t rr_pipe[$];
    int rr_age[$];
    task automatic release_tag(input int t);
        tag_busy[t] = 0; cplh_out -= tag_cplh[t]; cpld_out -= tag_cpld[t]; reads_done++;
    endtask
    always @(posedge clk200) begin : ev_drive
        rr_t r;
        ev_ready <= ($urandom % 4) != 0;
        if (!rst && ev_valid && ev_ready) begin
            automatic int t = ev_tag;
            events++;
            if (!tag_busy[t] || tag_ignore[t]) err($sformatf("event for idle or killed tag %0d", t));
            else if (ev_error != 0) begin
                error_events++;
                if (!tag_expect_error[t]) err($sformatf("tag %0d error event %0d", t, ev_error));
                if (!ev_last || ev_rows != 0) err("error event must be last with no rows");
                tag_expect_error[t] = 0;
                tag_quarantined[t] = 1;     // engine policy: an error quarantines the tag
                release_tag(t);
            end else begin
                if (tag_expect_error[t]) err($sformatf("tag %0d expected an error event", t));
                if (int'(ev_first_row) != tag_progress[t]) err($sformatf("tag %0d first_row %0d, expected %0d", t, ev_first_row, tag_progress[t]));
                tag_progress[t] += ev_rows;
                if (ev_last != (tag_progress[t] == tag_rows[t])) err($sformatf("tag %0d last %0d at %0d/%0d rows", t, ev_last, tag_progress[t], tag_rows[t]));
                for (int i = 0; i < ev_rows; i++) begin
                    r.tag = t; r.row = int'(ev_first_row) + i; r.last_row = ev_last && i == ev_rows - 1;
                    rr_q.push_back(r);
                end
                if (ev_rows == 0) err("successful event without rows");
            end
        end
        // one RAM read per cycle; data checked three edges later
        rr_en <= 0;
        if (rr_q.size() != 0) begin
            r = rr_q.pop_front();
            rr_en <= 1; rr_addr <= {5'(r.tag), 4'(r.row)};
            rr_pipe.push_back(r); rr_age.push_back(0);
        end
        for (int i = 0; i < rr_age.size(); i++) rr_age[i]++;
        if (rr_age.size() != 0 && rr_age[0] == 4) begin
            r = rr_pipe.pop_front(); void'(rr_age.pop_front());
            for (int d = 0; d < 8; d++) begin
                longint dw = (tag_addr[r.tag] >> 2) + 8 * r.row + d;
                if (rr_data[32*d +: 32] !== pattern(dw))
                    err($sformatf("tag %0d row %0d DW %0d: %h, expected %h", r.tag, r.row, d, rr_data[32*d +: 32], pattern(dw)));
            end
            rows_checked++;
            if (r.last_row) release_tag(r.tag);
        end
    end

    // Posted stream: rows and header in either order.
    logic [255:0] wr_shadow_rows[$];
    longint wr_push_addr[$]; int wr_push_len[$];
    logic [31:0] c2h_expect [longint];
    int wr_state = 0, wr_rows_left = 0, msi_requested [4], cq_pushed [4];
    wr_op_t cur;
    always @(posedge clk200) begin : wr_drive
        if (rst) begin wd_valid <= 0; wh_valid <= 0; wr_state = 0; end
        else begin
            if (wd_valid && wd_ready) wd_valid <= 0;
            if (wh_valid && wh_ready) wh_valid <= 0;
            case (wr_state)
                0: if (wr_ops.size() != 0) begin
                       cur = wr_ops.pop_front();
                       wr_rows_left = cur.half ? 1 : cur.rows;
                       wr_push_addr.push_back(cur.addr); wr_push_len.push_back(cur.half ? 4 : 8 * cur.rows);
                       wr_state = cur.hdr_first ? 1 : 2;
                   end
                1, 3: if (!wh_valid || wh_ready) begin   // header
                       wh_valid <= 1; wh_addr <= cur.addr[63:2]; wh_is64 <= cur.addr >= 64'h1_0000_0000;
                       wh_rows <= 5'(cur.rows); wh_half <= cur.half; wh_msi <= cur.msi; wh_msi_num <= 5'(cur.vec);
                       wr_state = (wr_state == 1) ? 2 : 0;
                   end
                2: if ((!wd_valid || wd_ready) && ($urandom % 4 != 0)) begin   // rows
                       logic [255:0] row;
                       automatic int k = (cur.half ? 1 : cur.rows) - wr_rows_left;
                       for (int d = 0; d < 8; d++) row[32*d +: 32] = $urandom;
                       for (int d = 0; d < (cur.half ? 4 : 8); d++) c2h_expect[(cur.addr >> 2) + 8 * k + d] = row[32*d +: 32];
                       wd_valid <= 1; wd_row <= row;
                       wr_rows_left--;
                       if (wr_rows_left == 0) wr_state = cur.hdr_first ? 0 : 3;
                   end
                default: ;
            endcase
        end
    end

    // ================================================================ control
    logic [7:0] regs [2][65536];
    logic [261:0] cpq[$];
    int bar_reads = 0, bar_writes = 0, bar_ca = 0;
    function automatic int byte_count(input int len, input logic [3:0] f, input logic [3:0] l);
        int first = -1, last = -1;
        for (int i = 0; i < 4 * len; i++) begin
            logic [3:0] be = (i < 4) ? f : (i >= 4 * (len - 1)) ? l : 4'hf;
            if (len == 1) be = f;
            if (be[i % 4]) begin if (first < 0) first = i; last = i; end
        end
        return first < 0 ? 1 : last - first + 1;
    endfunction
    task automatic build_completion(input bit ca);
        logic [31:0] dws[$];
        int len = ca ? 0 : int'(rq_len);
        logic [3:0] f = rq_first_be;
        int fb = f[0] ? 0 : f[1] ? 1 : f[2] ? 2 : f[3] ? 3 : 0;
        logic [6:0] la = ca ? {rq_addr[6:2], 2'b00} : {rq_addr[6:2], 2'(fb)};
        int n, nb;
        logic [261:0] w;
        dws.delete();
        dws.push_back({ca ? 3'b000 : 3'b010, 5'b01010, 1'b0, rq_ctx[4:2], 4'b0, 2'b00, rq_ctx[1:0], 2'b00, 10'(len)});
        dws.push_back({cfg_busdev_125, 3'b000, ca ? 3'b100 : 3'b000, 1'b0,
                       ca ? 12'd0 : 12'(byte_count(len, f, len == 1 ? 4'h0 : rq_last_be))});
        dws.push_back({rq_ctx[28:13], rq_ctx[12:5], 1'b0, la});
        if (!ca) begin
            if (!la[2]) dws.push_back(32'h0);
            for (int i = 0; i < len; i++) begin
                logic [31:0] v;
                for (int b = 0; b < 4; b++) v[8*b +: 8] = regs[rq_bar2][(int'(rq_addr) + 4*i + b) & 16'hffff];
                dws.push_back(v);
            end
        end
        n = dws.size(); nb = (n + 7) / 8;
        for (int p = 0; p < n; p += 8) begin
            w = '0;
            for (int i = 0; i < 8 && p + i < n; i++) w[32*i +: 32] = dws[p + i];
            w[259] = p == 0; w[258] = p + 8 >= n;
            w[257:256] = (p + 8 >= n) ? 2'(4 - (n - p + 1) / 2) : 2'd0;
            w[261:260] = 2'(nb);
            cpq.push_back(w);
        end
    endtask
    always @(posedge clk125) begin : ctrl
        rq_ready <= ($urandom % 3) != 0;
        if (!rst && rq_valid && rq_ready) begin
            if (rq_write) begin
                bar_writes++;
                if (rq_len == 5'd1)
                    for (int b = 0; b < 4; b++)
                        if (rq_first_be[b]) regs[rq_bar2][int'(rq_addr) + b] = rq_wdata[8*b +: 8];
            end else if (rq_len == 0) begin
                bar_ca++; build_completion(1);
            end else begin
                bar_reads++; build_completion(0);
            end
        end
        if (rst) cp_valid <= 0;
        else begin
            if (cp_valid && cp_ready) cp_valid <= 0;
            if ((!cp_valid || cp_ready) && cpq.size() != 0) begin
                automatic logic [261:0] w = cpq.pop_front();
                cp_valid <= 1; cp_beat <= w[255:0]; cp_empty <= w[257:256];
                cp_eop <= w[258]; cp_sop <= w[259]; cp_nbeats <= w[261:260];
            end
        end
    end

    // ================================================================ MSI order
    // Each MSI must follow at least one new CQ write of its vector at the host.
    int cq_seen_at_raise [4], msi_raises = 0;
    logic msi_q = 0;
    function automatic int cq_writes_logged(input int v);
        int n = 0;
        for (int i = 0; i < bfm.wlog_addr.size(); i++)
            if (bfm.wlog_addr[i] >= 64'h9800_0000 + 64'(v) * 4096 && bfm.wlog_addr[i] < 64'h9800_0000 + 64'(v + 1) * 4096) n++;
        return n;
    endfunction
    always @(posedge clk250) begin
        msi_q <= app_msi_req;
        if (app_msi_req && !msi_q) begin
            automatic int v = int'(app_msi_num);
            automatic int n = cq_writes_logged(int'(app_msi_num));
            msi_raises++;
            if (v > 3) err($sformatf("MSI vector %0d", v));
            else begin
                if (n <= cq_seen_at_raise[v]) err($sformatf("MSI %0d raised before its CQ write reached the host", v));
                cq_seen_at_raise[v] = n;
            end
        end
    end

    // ================================================================ stimulus
    function automatic longint h2c_addr(input int rows);
        longint page = (($urandom % 3 == 0) ? 64'h0000_0012_0000_0000 : 64'h0000_0000_8000_0000)
                       + 64'(($urandom % 256) * 4096);
        int slots = 128 - rows + 1;   // 32 B slots in a page
        return page + 64'(32 * ($urandom % slots));
    endfunction
    longint c2h_ptr = 64'h0000_0000_9000_0000, c2h_ptr_hi = 64'h0000_0013_0000_0000;
    int cq_idx [4];
    task automatic c2h_packet(input int rows, input bit hi);
        wr_op_t o;
        longint p = hi ? c2h_ptr_hi : c2h_ptr;
        if ((p % 4096) + 32 * rows > 4096) p = (p / 4096 + 1) * 4096;
        o.addr = p; o.rows = rows; o.half = 0; o.msi = 0; o.vec = 0; o.hdr_first = $urandom % 2;
        wr_ops.push_back(o);
        if (hi) c2h_ptr_hi = p + 32 * rows; else c2h_ptr = p + 32 * rows;
    endtask
    task automatic cq_entry(input int v, input bit msi);
        wr_op_t o;
        o.addr = 64'h9800_0000 + 64'(v) * 4096 + 64'(16 * (cq_idx[v] % 256));
        o.rows = 1; o.half = 1; o.msi = msi; o.vec = v; o.hdr_first = $urandom % 2;
        cq_idx[v]++; cq_pushed[v]++;
        wr_ops.push_back(o);
    endtask
    task automatic h2c_read(input longint a, input int rows);
        rd_op_t o; o.addr = a; o.rows = rows; rd_ops.push_back(o);
    endtask

    task automatic wait_cycles(input int n); repeat (n) @(posedge clk250); endtask
    function automatic bit engine_quiet();
        for (int t = 0; t < 32; t++) if (tag_busy[t] && !tag_ignore[t]) return 0;
        return rd_ops.size() == 0 && wr_ops.size() == 0 && wr_state == 0 && !rd_valid && !wd_valid
               && !wh_valid && rr_q.size() == 0 && rr_pipe.size() == 0;
    endfunction
    task automatic wait_quiet(input string what);
        int t = 0;
        while (!(engine_quiet() && bfm.quiet() && cpq.size() == 0 && !cp_valid && edge_idle) && t < 400000) begin
            @(posedge clk250); t++;
        end
        if (t >= 400000) err($sformatf("%s: did not go quiet (engine %0d bfm %0d idle %0d rd_ops %0d wr_ops %0d)",
                                       what, engine_quiet(), bfm.quiet(), edge_idle, rd_ops.size(), wr_ops.size()));
        wait_cycles(50);
    endtask
    function automatic int late_count(); return int'(edge_counters[15:0]); endfunction
    function automatic int malformed_count(); return int'(edge_counters[23:16]); endfunction

    int n_h2c = 0, n_c2h = 0, n_cq = 0, n_bar = 0, n_msg = 0;
    initial begin
        int base_late, base_mal, base_rq;
        for (int b = 0; b < 2; b++) for (int i = 0; i < 65536; i++) regs[b][i] = 8'h00;
        for (int b = 0; b < 2; b++) for (int i = 0; i < 4096; i++) bfm.bar_shadow[b][i] = 8'h00;
        bfm.write_max_dw = 1;
        wait_cycles(20); rst = 0;
        // Configuration reaches the engine and control through the mirrors.
        while (cpl_spc_header == 0 || cfg_busdev_125 == 0 || !cfg_bme) @(posedge clk250);
        wait_cycles(300);    // one full tl_cfg rotation (16 x 8 cycles) plus the mirror
        if (cpl_spc_header != 8'd195 || cpl_spc_data != 12'd773) err("cpl_spc mirror");
        if (cfg_busdev_125 != 13'h0020) err("busdev mirror");
        if (cfg_mps != (MPS == 128 ? 3'd0 : MPS == 256 ? 3'd1 : 3'd2) || cfg_mrrs != 3'd2) err("MPS/MRRS from tl_cfg");

        // ---------------- phase 1: random traffic
        for (int k = 0; k < OPS; k++) begin
            automatic int r = $urandom % 20;
            if (r < 7) begin
                automatic int rows = ($urandom % 3 == 0) ? 1 : 1 + $urandom % 16;
                h2c_read(h2c_addr(rows), rows); n_h2c++;
            end else if (r < 12) begin
                c2h_packet(1 + $urandom % MPS_ROWS, $urandom % 3 == 0); n_c2h++;
            end else if (r < 14) begin
                cq_entry($urandom % 4, $urandom % 2); n_cq++;
            end else begin
                automatic int len = ($urandom % 5 == 0) ? 17 + $urandom % 40 : ($urandom % 2) ? 1 : 1 + $urandom % 16;
                automatic logic [3:0] f = ($urandom % 2) ? 4'hf : 4'($urandom);
                automatic logic [3:0] l = ($urandom % 2) ? 4'hf : 4'($urandom);
                if (len > 1 && f == 0) f = 4'h1;
                if (len > 1 && l == 0) l = 4'h8;
                while (bfm.rxq.size() > 24) @(posedge clk250);
                if ($urandom % 25 == 0) begin bfm.misc_request($urandom % 2, ($urandom % 2) ? 0 : 1 + $urandom % 4); n_msg++; end
                else begin bfm.bar_request($urandom % 2, $urandom % 2, 4 * ($urandom % 1000), len, f, l, $urandom % 2, 16); n_bar++; end
            end
            while (rd_ops.size() > 8 || wr_ops.size() > 8) @(posedge clk250);
            if ($urandom % 100 == 0) wait_cycles($urandom % 200);
        end
        wait_quiet("random phase");
        if (bfm.errors != 0 || errors != 0) $fatal(1, "random phase failed: tb %0d model %0d", errors, bfm.errors);
        $display("random phase ok: h2c %0d c2h %0d cq %0d bar %0d msgs %0d events %0d rows %0d msi %0d",
                 n_h2c, n_c2h, n_cq, n_bar, n_msg, events, rows_checked, bfm.msi_count);

        // ---------------- phase 2: UR completion -> error event, tag quarantined
        issue_only_tag = 3;
        bfm.force_status[8'd3] = 3'd1;
        h2c_read(64'h8000_4000, 8); tag_expect_error[3] = 1;
        wait_quiet("UR");
        if (!tag_quarantined[3] || error_events != 1) err("UR completion did not give one error event");

        // ---------------- phase 3: malformed completion, then the real ones late
        base_late = late_count(); base_mal = malformed_count();
        issue_only_tag = 4;
        bfm.hold_new_reads = 1;
        h2c_read(64'h8000_5000, 16); tag_expect_error[4] = 1;
        while (bfm.outstanding_reads() == 0) @(posedge clk250);
        bfm.hold_new_reads = 0;
        bfm.raw_completion(8'd4, 3'd0, 12'd512, 7'h04, 8);    // Lower Address bit 2 set
        while (tag_busy[4]) @(posedge clk250);
        bfm.withhold_tag(8'd4, 0);                              // real completions now arrive late
        wait_quiet("malformed");
        wait_cycles(400);                                       // counters cross by word mirror
        if (malformed_count() - base_mal != 1) err($sformatf("malformed count +%0d, expected 1", malformed_count() - base_mal));
        if (late_count() - base_late < 1) err("late completions after a malformed one were not counted");

        // ---------------- phase 4: kill (timeout quarantine), late delivery
        base_late = late_count();
        issue_only_tag = 5;
        bfm.hold_new_reads = 1;
        h2c_read(64'h12_0000_6000, 16);
        while (bfm.outstanding_reads() == 0) @(posedge clk250);
        bfm.hold_new_reads = 0;
        wait_cycles(200);
        // engine timeout: quarantine the tag and tell the edge
        @(posedge clk200); kill_valid <= 1; kill_tag <= 5'd5;
        @(posedge clk200); while (!kill_ready) @(posedge clk200); kill_valid <= 0;
        tag_ignore[5] = 1; tag_quarantined[5] = 1;
        wait_cycles(100);
        bfm.withhold_tag(8'd5, 0);
        while (bfm.outstanding_reads() != 0) @(posedge clk250);
        tag_busy[5] = 0; cplh_out -= tag_cplh[5]; cpld_out -= tag_cpld[5];
        wait_quiet("kill");
        wait_cycles(400);
        if (late_count() - base_late < 2) err($sformatf("killed tag: late +%0d, expected at least 2", late_count() - base_late));
        issue_only_tag = -1;

        // ---------------- phase 5: BME off holds DMA, register reads continue
        bfm.bme = 0;
        wait_cycles(400);
        for (int i = 0; i < 4; i++) h2c_read(h2c_addr(4), 4);
        for (int i = 0; i < 4; i++) c2h_packet(2, 0);
        cq_entry(1, 1);
        bfm.bar_request(1, 1, 64, 1, 4'hf, 4'h0, 0, 16);
        bfm.bar_request(1, 0, 64, 1, 4'hf, 4'h0, 0, 16);
        wait_cycles(3000);
        if (bfm.outstanding_reads() != 0 || bfm.wlog_addr.size() != wr_push_addr.size() - 5)
            err("DMA traffic left the edge with Bus Master Enable off");
        if (bfm.np_out.size() != 0) err("register read not served with Bus Master Enable off");
        bfm.bme = 1;
        wait_quiet("BME");

        // ---------------- final checks
        if (bfm.wlog_addr.size() != wr_push_addr.size()) err($sformatf("host saw %0d posted writes, engine pushed %0d", bfm.wlog_addr.size(), wr_push_addr.size()));
        else for (int i = 0; i < wr_push_addr.size(); i++)
            if (bfm.wlog_addr[i] != wr_push_addr[i] || bfm.wlog_len[i] != wr_push_len[i]) begin
                err($sformatf("posted write %0d out of order: host %h/%0d, pushed %h/%0d", i, bfm.wlog_addr[i], bfm.wlog_len[i], wr_push_addr[i], wr_push_len[i]));
                break;
            end
        foreach (c2h_expect[a]) if (bfm.host_read(a) !== c2h_expect[a]) begin
            err($sformatf("C2H data at %h: %h, expected %h", a * 4, bfm.host_read(a), c2h_expect[a])); break;
        end
        if (edge_counters[63:56] != 8'd0) err($sformatf("edge sticky flags %b", edge_counters[63:56]));
        if (int'(edge_counters[31:24]) != 0) err("requests dropped");
        if (msi_raises == 0 || msi_raises != bfm.msi_count) err($sformatf("MSI raises %0d acks %0d", msi_raises, bfm.msi_count));
        if (cpl_pending) err("cpl_pending with no reads outstanding");
        if (bfm.errors != 0 || errors != 0) $fatal(1, "goblindma_edge failed: tb %0d model %0d", errors, bfm.errors);
        $display("GOBLINDMA_EDGE_PASS mps=%0d rcb=%0d h2c=%0d c2h=%0d cq=%0d bar=%0d bar_cpl=%0d ca=%0d events=%0d rows=%0d msi=%0d late=%0d malformed=%0d",
                 MPS, RCB, n_h2c, n_c2h, n_cq, n_bar, bfm.bar_completions, bar_ca, events, rows_checked,
                 bfm.msi_count, late_count(), malformed_count());
        $finish;
    end
    initial begin #80000000; $fatal(1, "timeout: tb errors %0d model errors %0d", errors, bfm.errors); end
endmodule

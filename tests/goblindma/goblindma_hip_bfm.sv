`timescale 1ns/1ps
// Root-port + Stratix V HIP model at the 256-bit Avalon-ST application
// interface, for the video DMA edge (docs/GOBLINDMA_SPEC.md,
// docs/GOBLINDMA_REVIEW.md section 3). Simulation only; Verilator (uses
// associative arrays, which Icarus 12 lacks).
//
// What it models (each rule is an assumption of the spec; the model must not
// be more lenient than the real HIP or the host):
//  - RX framing: one TLP per beat at most, starting at DW0; payload qword-
//    aligned to its address (pad after a 3DW header when addr[2]=0, after a
//    4DW header when addr[2]=1; completions use Lower Address); rx_st_empty in
//    qwords; readyLatency 3 on rx_st_ready.
//  - TX checks: readyLatency 3 on tx_st_ready; the same pad rule; empty;
//    3DW below 4 GiB, 4DW at or above; no 4 KiB crossing; MPS/MRRS limits;
//    duplicate outstanding tags; completion-buffer reservation against
//    ko_cpl_spc (CplD = ceil(bytes/16), CplH = 64 B RCB segments, review F3).
//  - Host memory: deterministic pattern per DW address unless written.
//  - Completer for the DUT's reads: splits at RCB boundaries (64 or 128 B),
//    each completion <= MPS, completions of one request in address order,
//    requests interleaved, random delay; tags can be withheld and released
//    late (review F4 tests) or answered with UR/CA.
//  - Requester for the DUT's BAR0/BAR2: random MRd/MWr of any length and byte
//    enables; checks every DUT completion's fields (requester ID, tag, status,
//    Byte Count, Lower Address, length) and, optionally, data against a
//    shadow of plain memory.
//  - tl_cfg rotation with MPS, MRRS, RCB, BME, MSI enable and bus/device.
//
// Every violation increments `errors` and prints one line; tests read it.
// Note: Verilator 5.032 keeps the contents of a local queue in an automatic task
// between calls, so every local queue is cleared explicitly before use.
module goblindma_hip_bfm #(
    parameter int MPS_BYTES = 256,
    parameter int MRRS_BYTES = 512,
    parameter int RCB_BYTES = 64,
    parameter int KO_CPLH = 195,
    parameter int KO_CPLD = 773,
    parameter logic [15:0] ROOT_ID = 16'h0000,
    parameter logic [12:0] BUSDEV = 13'h0020,   // {bus 8, device 5}: bus 1, device 0 (ID 0x0100)
    parameter bit CHECK_BAR_DATA = 1'b0,
    parameter int BAR_BYTES = 4096,
    parameter int RX_READY_LOW_MAX = 256   // longest legal rx_st_ready stall
) (
    input  logic         clk,
    input  logic         rst,
    // HIP -> DUT
    output logic [255:0] rx_st_data,
    output logic         rx_st_sop, rx_st_eop, rx_st_valid, rx_st_err,
    output logic [1:0]   rx_st_empty,
    output logic [7:0]   rx_st_bar,
    input  logic         rx_st_ready, rx_st_mask,
    // DUT -> HIP
    input  logic [255:0] tx_st_data,
    input  logic         tx_st_sop, tx_st_eop, tx_st_valid, tx_st_err,
    input  logic [1:0]   tx_st_empty,
    output logic         tx_st_ready,
    output logic [3:0]   tl_cfg_add,
    output logic [31:0]  tl_cfg_ctl,
    output logic [7:0]   ko_cpl_spc_header,
    output logic [11:0]  ko_cpl_spc_data,
    input  logic         app_msi_req,
    output logic         app_msi_ack
);
    // ------------------------------------------------------------------ knobs
    int errors = 0;
    int rx_gap_pct = 25;        // % of cycles the RX driver idles
    int tx_ready_low_pct = 20;  // % of cycles tx_st_ready is low
    int cpl_delay_max = 40;     // completion latency, cycles
    int cpl_delay_base = 4;     // fixed part of the completion latency, cycles
    bit bme = 1'b1, msi_enable = 1'b1;
    bit hold_new_reads = 1'b0;  // new DUT reads arrive withheld (F4 tests)
    int write_max_dw = 1 << 30;
    longint ur_addr = -1;       // one-shot: the next DUT read of this address gets UR // BAR writes longer than this are not applied to the shadow
    logic [7:0] next_root_tag = 0;

    task automatic fail(input string msg);
        errors++;
        $display("[%0t] BFM ERROR: %s", $time, msg);
    endtask

    // ------------------------------------------------------------ host memory
    logic [31:0] host_mem [longint];
    function automatic logic [31:0] host_pattern(input longint dw_addr);
        logic [63:0] x = 64'(dw_addr) * 64'h9e3779b97f4a7c15;
        return x[63:32] ^ x[31:0];
    endfunction
    function automatic logic [31:0] host_read(input longint dw_addr);
        return host_mem.exists(dw_addr) ? host_mem[dw_addr] : host_pattern(dw_addr);
    endfunction
    // Host-memory write log (address order of arrival), for ordering checks.
    longint wlog_addr[$];
    int wlog_len[$];

    // ------------------------------------------------------------- RX driver
    // Each beat: {err, bar[7:0], empty[1:0], eop, sop, data[255:0]}.
    typedef logic [267:0] beat_t;
    beat_t rxq[$];
    logic [31:0] pkt[$];          // TLP under construction (DWs, no pad)

    function automatic bit hdr_4dw(input logic [31:0] dw0); return dw0[29]; endfunction
    function automatic bit hdr_data(input logic [31:0] dw0); return dw0[30]; endfunction

    // Serialise pkt[] into beats with the Stratix V pad rule.
    task automatic commit_rx(input logic [7:0] bar);
        logic [31:0] dws[$];
        int hdr_len, n, used_qw;
        bit pad;
        beat_t b;
        dws.delete();  // clear: the simulator may keep local queues between calls
        hdr_len = hdr_4dw(pkt[0]) ? 4 : 3;
        pad = hdr_data(pkt[0]) && (hdr_4dw(pkt[0]) ? pkt[3][2] : !pkt[2][2]);
        for (int i = 0; i < hdr_len; i++) dws.push_back(pkt[i]);
        if (pad) dws.push_back(32'hbad0_0bad);
        for (int i = hdr_len; i < pkt.size(); i++) dws.push_back(pkt[i]);
        n = dws.size();
        for (int pos = 0; pos < n; pos += 8) begin
            b = '0;
            for (int i = 0; i < 8; i++)
                b[32*i +: 32] = (pos + i < n) ? dws[pos + i] : $urandom;
            b[256] = (pos == 0);
            b[257] = (pos + 8 >= n);
            if (pos + 8 >= n) begin
                used_qw = (n - pos + 1) / 2;
                b[259:258] = 2'(4 - used_qw);
            end
            b[267:260] = bar;
            rxq.push_back(b);
        end
        pkt.delete();
    endtask

    logic [2:0] rx_rdy_q;
    int rx_ready_low_run = 0;
    always @(posedge clk) begin : rx_drive
        beat_t b;
        rx_ready_low_run <= (rst || rx_st_ready) ? 0 : rx_ready_low_run + 1;
        if (rx_ready_low_run == RX_READY_LOW_MAX) fail($sformatf("rx_st_ready low for %0d cycles", RX_READY_LOW_MAX));
        rx_rdy_q <= {rx_rdy_q[1:0], rx_st_ready};
        rx_st_valid <= 1'b0;
        if (rst) begin
            rx_rdy_q <= '0;
        end else if (rxq.size() != 0 && rx_rdy_q[1] && ($urandom % 100) >= rx_gap_pct) begin
            // Drive for the cycle sampled at the next edge; legal if ready was
            // sampled high three edges before that one (readyLatency 3).
            b = rxq.pop_front();
            rx_st_data <= b[255:0];
            rx_st_sop <= b[256]; rx_st_eop <= b[257];
            rx_st_empty <= b[259:258]; rx_st_bar <= b[267:260];
            rx_st_err <= 1'b0;
            rx_st_valid <= 1'b1;
        end
    end

    // --------------------------------------------- completer for DUT reads
    typedef struct {
        logic [7:0] tag;
        longint base;        // request address
        longint addr;        // next byte address to complete
        int remaining;       // bytes
        int ready_at;        // cycle at which the next completion may go
        bit withheld;
        logic [2:0] status;  // 0 SC, 1 UR, 4 CA
        int cplh, cpld;      // reserved credits
    } rd_t;
    rd_t rd_pending[$];
    // Read data is taken when the request arrives. PCIe lets a later posted
    // write pass a read, so the DUT may not rely on either order; the model
    // picks the request-time value to stay deterministic.
    logic [31:0] rd_data [256][1024];
    int cycle = 0;
    int cplh_used = 0, cpld_used = 0;
    bit tag_busy [256];
    logic [2:0] force_status [256];   // per-tag status override for the next read

    task automatic withhold_tag(input logic [7:0] tag, input bit hold);
        for (int i = 0; i < rd_pending.size(); i++)
            if (rd_pending[i].tag == tag) rd_pending[i].withheld = hold;
    endtask
    function automatic int outstanding_reads(); return rd_pending.size(); endfunction

    // Emit one completion for pending read i (in address order).
    task automatic emit_completion(input int i);
        rd_t r = rd_pending[i];
        int to_boundary, seg, len_dw;
        logic [11:0] bc;
        logic [6:0] la;
        if (r.status != 3'd0) begin
            // UR/CA: one completion without data ends the request.
            pkt.push_back({3'b000, 5'b01010, 1'b0, 3'b000, 4'b0, 1'b0, 1'b0, 2'b00, 2'b00, 10'd0});
            pkt.push_back({ROOT_ID, r.status, 1'b0, 12'(r.remaining)});
            pkt.push_back({BUSDEV, 3'b000, r.tag, 1'b0, 7'(r.addr)});
            commit_rx(8'h00);
            release_read(i);
            return;
        end
        to_boundary = RCB_BYTES - int'(r.addr % RCB_BYTES);
        seg = to_boundary;
        // Extend by whole RCBs at random, within MPS and the remaining bytes.
        while (seg + RCB_BYTES <= MPS_BYTES && seg + RCB_BYTES <= r.remaining && ($urandom % 3 != 0))
            seg += RCB_BYTES;
        if (seg > r.remaining) seg = r.remaining;
        len_dw = (seg + 3) / 4;
        bc = 12'(r.remaining);
        la = 7'(r.addr);
        pkt.push_back({3'b010, 5'b01010, 1'b0, 3'b000, 4'b0, 1'b0, 1'b0, 2'b00, 2'b00, 10'(len_dw)});
        pkt.push_back({ROOT_ID, 3'b000, 1'b0, bc});
        pkt.push_back({BUSDEV, 3'b000, r.tag, 1'b0, la});
        for (int d = 0; d < len_dw; d++) pkt.push_back(rd_data[r.tag][int'((r.addr - r.base) >> 2) + d]);
        commit_rx(8'h00);
        rd_pending[i].addr += seg;
        rd_pending[i].remaining -= seg;
        rd_pending[i].ready_at = cycle + ($urandom % 4);
        if (rd_pending[i].remaining <= 0) release_read(i);
    endtask

    task automatic release_read(input int i);
        cplh_used -= rd_pending[i].cplh;
        cpld_used -= rd_pending[i].cpld;
        tag_busy[rd_pending[i].tag] = 1'b0;
        rd_pending.delete(i);
    endtask

    always @(posedge clk) begin : completer
        int pick;
        cycle <= cycle + 1;
        if (!rst && rd_pending.size() != 0 && rxq.size() < 8) begin
            pick = $urandom % rd_pending.size();
            if (!rd_pending[pick].withheld && cycle >= rd_pending[pick].ready_at)
                emit_completion(pick);
        end
    end

    // ---------------------------------------- requester for DUT BAR access
    typedef struct {
        logic [7:0] tag;
        bit bar2;
        int byte_count;      // expected total bytes
        logic [6:0] lower;   // expected Lower Address
        int len_dw;
        bit expect_ca;
        longint offset;      // byte offset in the BAR, DW aligned
    } np_t;
    np_t np_out[$];
    logic [7:0] bar_shadow [2][BAR_BYTES];
    logic [7:0] np_expect [256][64];   // read data snapshot at request time, by tag

    // PCIe byte count for a read of len DW with the given byte enables.
    function automatic int read_byte_count(input int len, input logic [3:0] fbe, input logic [3:0] lbe);
        int lead, trail;
        if (len == 1) begin
            if (fbe == 4'b0) return 1;
            lead = 0; while (!fbe[lead]) lead++;
            trail = 3; while (!fbe[trail]) trail--;
            return trail - lead + 1;
        end
        lead = 0; while (lead < 4 && !fbe[lead]) lead++;
        trail = 0; while (trail < 4 && !lbe[3 - trail]) trail++;
        return len * 4 - lead - trail;
    endfunction
    function automatic int first_byte(input logic [3:0] fbe);
        for (int i = 0; i < 4; i++) if (fbe[i]) return i;
        return 0;
    endfunction

    function automatic bit root_tag_busy(input logic [7:0] t);
        foreach (np_out[i]) if (np_out[i].tag == t) return 1'b1;
        return 1'b0;
    endfunction
    // Issue a BAR request. addr is a byte offset in the BAR (DW aligned);
    // high selects a 4DW header with the BAR placed above 4 GiB.
    task automatic bar_request(input bit bar2, input bit write, input int offset,
                               input int len, input logic [3:0] fbe, input logic [3:0] lbe,
                               input bit high, input int max_ok_dw);
        logic [7:0] tag;
        longint addr = (high ? 64'h0000_0040_0000_0000 : 64'h0000_0000_f000_0000) + offset;
        logic [31:0] dw0;
        // A root port never reuses the tag of an outstanding read: skip them
        // (completions can wait behind the DUT's posted writes, so many reads
        // may be outstanding).
        while (root_tag_busy(next_root_tag)) begin
            if (np_out.size() >= 255) @(posedge clk); else next_root_tag++;
        end
        tag = next_root_tag;
        next_root_tag++;
        if (len == 1) lbe = 4'b0000;
        dw0 = {1'b0, write, high, 5'b00000, 1'b0, 3'b000, 4'b0, 1'b0, 1'b0, 2'b00, 2'b00, 10'(len)};
        pkt.push_back(dw0);
        pkt.push_back({ROOT_ID, tag, lbe, fbe});
        if (high) begin pkt.push_back(addr[63:32]); pkt.push_back({addr[31:2], 2'b00}); end
        else pkt.push_back({addr[31:2], 2'b00});
        if (write) begin
            for (int d = 0; d < len; d++) begin
                logic [31:0] w = $urandom;
                logic [3:0] be = (d == 0) ? fbe : (d == len - 1) ? lbe : 4'hf;
                pkt.push_back(w);
                if (len <= max_ok_dw && len <= write_max_dw)
                    for (int b = 0; b < 4; b++)
                        if (be[b] && offset + 4*d + b < BAR_BYTES) bar_shadow[bar2][offset + 4*d + b] = w[8*b +: 8];
            end
        end else begin
            np_t e;
            e.tag = tag; e.bar2 = bar2; e.len_dw = len; e.offset = offset;
            e.expect_ca = len > max_ok_dw;
            e.byte_count = read_byte_count(len, fbe, len == 1 ? 4'b0 : lbe);
            for (int o = 0; o < 64; o++)
                np_expect[tag][o] = (o < 4*len && offset + o < BAR_BYTES) ? bar_shadow[bar2][offset + o] : 8'h00;
            e.lower = {addr[6:2], 2'(first_byte(fbe))};
            np_out.push_back(e);
        end
        commit_rx(bar2 ? 8'b0000_0100 : 8'b0000_0001);
    endtask

    // Exact-value register access for system benches (3DW header, BAR below
    // 4 GiB). mmio_write32: one DW, all byte enables. mmio_read: 1..64 DW
    // with the given byte enables; waits for the completion and returns its
    // data (up to 16 DW) and whether it was a Completer Abort. The usual
    // completion checks apply (max_ok_dw 16: longer reads must be CA).
    logic [31:0] cap_data [256][16];
    bit cap_done [256];
    bit cap_ca [256];
    task automatic mmio_write32(input bit bar2, input int offset, input logic [31:0] value);
        logic [7:0] tag = next_root_tag;
        next_root_tag++;
        pkt.push_back({3'b010, 5'b00000, 14'd0, 10'd1});
        pkt.push_back({ROOT_ID, tag, 4'b0000, 4'b1111});
        pkt.push_back((32'hf000_0000 + 32'(offset)) & 32'hffff_fffc);
        pkt.push_back(value);
        for (int b = 0; b < 4; b++) if (offset + b < BAR_BYTES) bar_shadow[bar2][offset + b] = value[8*b +: 8];
        commit_rx(bar2 ? 8'b0000_0100 : 8'b0000_0001);
    endtask
    task automatic mmio_read(input bit bar2, input int offset, input int len,
                             input logic [3:0] fbe, input logic [3:0] lbe,
                             output logic [31:0] data [16], output bit ca);
        logic [7:0] tag = next_root_tag;
        int t = 0;
        cap_done[tag] = 0;
        bar_request(bar2, 1'b0, offset, len, fbe, lbe, 1'b0, 16);
        while (!cap_done[tag] && t < 100000) begin @(posedge clk); t++; end
        if (!cap_done[tag]) fail($sformatf("mmio_read tag %0d: no completion", tag));
        data = cap_data[tag];
        ca = cap_ca[tag];
    endtask
    function automatic logic [31:0] mmio_value(input logic [31:0] data [16]);
        return data[0];
    endfunction

    // A completion with arbitrary fields for negative tests (data from the
    // host pattern at an arbitrary address; no bookkeeping).
    task automatic raw_completion(input logic [7:0] tag, input logic [2:0] status,
                                  input logic [11:0] bc, input logic [6:0] la, input int len_dw);
        pkt.push_back({1'b0, len_dw != 0, 1'b0, 5'b01010, 14'd0, 10'(len_dw)});
        pkt.push_back({ROOT_ID, status, 1'b0, bc});
        pkt.push_back({BUSDEV, 3'b000, tag, 1'b0, la});
        for (int d = 0; d < len_dw; d++) pkt.push_back(host_pattern(64'h1000 + d));
        commit_rx(8'h00);
    endtask

    // Inbound TLPs the DUT must absorb without a completion: a message
    // (Msg, routed to the endpoint, optional data) or an unsupported type.
    task automatic misc_request(input bit message, input int len_dw);
        logic [4:0] typ = message ? 5'b10100 : 5'b00110;   // Msg local / reserved
        bit data = len_dw != 0;
        pkt.push_back({1'b0, data, 1'b1, typ, 14'd0, 10'(len_dw)});
        pkt.push_back({ROOT_ID, next_root_tag, 8'h7f});
        pkt.push_back($urandom); pkt.push_back($urandom & 32'hffff_fff8);
        for (int d = 0; d < len_dw; d++) pkt.push_back($urandom);
        next_root_tag++;
        commit_rx(8'h00);
    endtask

    // ------------------------------------------------------------ TX monitor
    logic [2:0] tx_rdy_q;
    logic [31:0] txp[$];          // DWs of the TLP being received (pad removed)
    int tx_hdr_len, tx_pad, tx_total_dw, tx_seen_dw;
    bit tx_in_pkt;

    always @(posedge clk) begin
        tx_rdy_q <= {tx_rdy_q[1:0], tx_st_ready};
        if (rst) tx_st_ready <= 1'b0;
        else tx_st_ready <= ($urandom % 100) >= tx_ready_low_pct;
        if (rst) begin
            tx_rdy_q <= '0; tx_in_pkt = 1'b0;
        end else if (tx_st_valid) begin
            if (!tx_rdy_q[2]) fail("tx_st_valid without tx_st_ready three cycles earlier");
            tx_take_beat();
        end
    end

    task automatic tx_take_beat();
        logic [31:0] dw0;
        int start, used_qw, expect_empty;
        if (tx_st_sop) begin
            if (tx_in_pkt) fail("tx sop inside a packet");
            txp.delete();
            dw0 = tx_st_data[31:0];
            tx_hdr_len = dw0[29] ? 4 : 3;
            tx_pad = dw0[30] && (dw0[29] ? tx_st_data[96+2] : !tx_st_data[64+2]);
            tx_total_dw = tx_hdr_len + tx_pad + (dw0[30] ? (dw0[9:0] == 0 ? 1024 : int'(dw0[9:0])) : 0);
            tx_seen_dw = 0;
            tx_in_pkt = 1'b1;
        end else if (!tx_in_pkt) begin
            fail("tx beat outside a packet");
            return;
        end
        start = tx_seen_dw;
        for (int i = 0; i < 8; i++) begin
            int pos = start + i;
            if (pos < tx_total_dw && !(tx_pad && pos == tx_hdr_len))
                txp.push_back(tx_st_data[32*i +: 32]);
        end
        tx_seen_dw += 8;
        if (tx_st_eop != (tx_seen_dw >= tx_total_dw)) fail($sformatf("tx eop at %0d DW, packet is %0d DW", tx_seen_dw, tx_total_dw));
        if (tx_st_eop) begin
            used_qw = (tx_total_dw - start + 1) / 2;
            expect_empty = 4 - used_qw;
            if (tx_st_empty != 2'(expect_empty)) fail($sformatf("tx_st_empty %0d, expected %0d", tx_st_empty, expect_empty));
            tx_in_pkt = 1'b0;
            tx_decode();
        end
    endtask

    task automatic tx_decode();
        logic [31:0] dw0 = txp[0];
        logic [2:0] fmt = dw0[31:29];
        logic [4:0] typ = dw0[28:24];
        int len = (dw0[9:0] == 0) ? 1024 : int'(dw0[9:0]);
        longint addr;
        bit four = fmt[0];
        if (typ == 5'b00000) begin
            addr = four ? {txp[2], txp[3][31:2], 2'b00} : {32'd0, txp[2][31:2], 2'b00};
            if (four && addr < 64'h1_0000_0000) fail("4DW header for an address below 4 GiB");
            if (((addr & 64'hfff) + 4*len) > 4096) fail($sformatf("request crosses 4 KiB at %h len %0d", addr, len));
            if (!bme) fail("request issued with bus master disabled");
            if (fmt[1]) begin
                if (4*len > MPS_BYTES) fail($sformatf("MWr of %0d DW exceeds MPS", len));
                for (int d = 0; d < len; d++) host_mem[(addr >> 2) + d] = txp[(four ? 4 : 3) + d];
                wlog_addr.push_back(addr); wlog_len.push_back(len);
            end else begin
                rd_t r;
                logic [7:0] tag = txp[1][15:8];
                int bytes = 4*len;
                int segs = int'((addr + bytes - 1) / 64 - addr / 64) + 1;
                if (4*len > MRRS_BYTES) fail($sformatf("MRd of %0d DW exceeds MRRS", len));
                if (tag_busy[tag]) fail($sformatf("tag %0d reused while outstanding", tag));
                r.tag = tag; r.base = addr; r.addr = addr; r.remaining = bytes;
                for (int d = 0; d < len && d < 1024; d++) rd_data[tag][d] = host_read((addr >> 2) + d);
                r.ready_at = cycle + cpl_delay_base + ($urandom % cpl_delay_max);
                r.withheld = hold_new_reads; r.status = force_status[tag]; force_status[tag] = 3'd0;
                if (addr == ur_addr) begin r.status = 3'd1; ur_addr = -1; end
                r.cplh = segs; r.cpld = (bytes + 15) / 16;
                cplh_used += r.cplh; cpld_used += r.cpld;
                if (cplh_used > KO_CPLH || cpld_used > KO_CPLD)
                    fail($sformatf("completion buffer overcommitted: CplH %0d/%0d CplD %0d/%0d", cplh_used, KO_CPLH, cpld_used, KO_CPLD));
                tag_busy[tag] = 1'b1;
                rd_pending.push_back(r);
            end
        end else if (typ == 5'b01010) begin
            check_dut_completion(fmt[1], len);
        end else begin
            fail($sformatf("unexpected TX TLP fmt %b type %b", fmt, typ));
        end
    endtask

    int bar_completions = 0;
    task automatic check_dut_completion(input bit has_data, input int len);
        logic [15:0] cpl_id = txp[1][31:16];
        logic [2:0] status = txp[1][15:13];
        logic [11:0] bc = txp[1][11:0];
        logic [15:0] req = txp[2][31:16];
        logic [7:0] tag = txp[2][15:8];
        logic [6:0] la = txp[2][6:0];
        int idx = -1;
        for (int i = 0; i < np_out.size(); i++) if (np_out[i].tag == tag) begin idx = i; break; end
        if (idx < 0) begin fail($sformatf("completion for unknown tag %0d", tag)); return; end
        if (req != ROOT_ID) fail("completion requester ID");
        if (cpl_id != {BUSDEV, 3'b000}) fail($sformatf("completer ID %h", cpl_id));
        if (np_out[idx].expect_ca) begin
            if (status != 3'b100 || has_data) fail($sformatf("over-length read tag %0d: status %b data %0d, expected CA", tag, status, has_data));
        end else begin
            if (status != 3'b000 || !has_data) fail($sformatf("read tag %0d: status %b, expected SC with data", tag, status));
            if (len != np_out[idx].len_dw) fail($sformatf("read tag %0d: length %0d, expected %0d", tag, len, np_out[idx].len_dw));
            if (int'(bc) != np_out[idx].byte_count) fail($sformatf("read tag %0d: byte count %0d, expected %0d", tag, bc, np_out[idx].byte_count));
            if (la != np_out[idx].lower) fail($sformatf("read tag %0d: lower address %h, expected %h", tag, la, np_out[idx].lower));
            if (CHECK_BAR_DATA)
                for (int d = 0; d < len; d++) for (int b = 0; b < 4; b++) begin
                    longint o = np_out[idx].offset + 4*d + b;
                    if (o < BAR_BYTES && txp[3 + d][8*b +: 8] !== np_expect[tag][4*d + b])
                        fail($sformatf("read tag %0d data byte %0d (offset 0x%0h): %h, expected %h",
                                       tag, 4*d + b, o, txp[3 + d][8*b +: 8], np_expect[tag][4*d + b]));
                end
        end
        for (int d = 0; d < 16; d++) cap_data[tag][d] = (has_data && d < len) ? txp[3 + d] : 32'h0;
        cap_ca[tag] = status == 3'b100;
        cap_done[tag] = 1;
        np_out.delete(idx);
        bar_completions++;
    endtask

    // ---------------------------------------------------------------- tl_cfg
    // Rotate through the 16 indices like the HIP; fields per RIFFA altera.vh
    // and Intel altpcierd_tl_cfg_sample.v (review section 2.8).
    function automatic logic [2:0] size_code(input int bytes);
        return bytes >= 4096 ? 3'd5 : bytes >= 2048 ? 3'd4 : bytes >= 1024 ? 3'd3 :
               bytes >= 512 ? 3'd2 : bytes >= 256 ? 3'd1 : 3'd0;
    endfunction
    int cfg_count = 0;
    always @(posedge clk) begin : cfg_rotate
        logic [3:0] a;
        cfg_count <= cfg_count + 1;
        if (cfg_count % 8 == 0) begin
            a = 4'((cfg_count / 8) % 16);
            tl_cfg_add <= a;
            case (a)
                4'h0: tl_cfg_ctl <= {1'b0, size_code(MRRS_BYTES), 4'b0, size_code(MPS_BYTES), 21'h0};
                4'h2: tl_cfg_ctl <= {12'h0, RCB_BYTES == 128, 19'h0};
                4'h3: tl_cfg_ctl <= {21'h0, bme, 10'h0};
                4'hd: tl_cfg_ctl <= {31'h0, msi_enable};
                4'hf: tl_cfg_ctl <= {19'h0, BUSDEV};
                default: tl_cfg_ctl <= $urandom;
            endcase
        end
    end
    assign ko_cpl_spc_header = 8'(KO_CPLH);
    assign ko_cpl_spc_data = 12'(KO_CPLD);

    // MSI handshake: acknowledge a request after a few cycles.
    int msi_count = 0;
    always @(posedge clk) begin
        app_msi_ack <= 1'b0;
        if (!rst && app_msi_req && !app_msi_ack && ($urandom % 4 == 0)) begin
            app_msi_ack <= 1'b1; msi_count++;
        end
    end

    function automatic bit quiet();
        return rxq.size() == 0 && rd_pending.size() == 0 && np_out.size() == 0 && !tx_in_pkt;
    endfunction
endmodule

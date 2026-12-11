`timescale 1ns/1ps
// Video DMA system test: root-port/HIP model + goblindma_top (edge + engine +
// 125 MHz register block) + a behavioural DDR line port + a BAR0 Avalon-MM
// slave model + a host driver model. Every control action is an MMIO TLP.
//
// Host driver: programs the rings over BAR2, writes 32 B descriptors into the
// SQ, rings SQ_TAIL, polls CQ entries by phase bit, checks every field, rings
// CQ_HEAD; error codes and status are read back over BAR2. Data checks:
// H2C card DDR = host source; C2H host destination = card DDR.
// Phases: registers and BAR0 (F1/F2 rules, timeouts); random traffic on both
// channels (ring wrap, MSI); invalid descriptor; UR on a data read;
// completion timeout with late delivery; DDR read and write errors; CQ full;
// starvation and engine reset; Phase C sequencer input (phase 14: grants,
// refusals, sink backpressure, reset with both producers, an error in a
// sequencer descriptor, the BAR2 test producer; +no14 skips it).
// +define+GOBLINDMA_TB_REAL_DDR: the behavioural DDR line model is replaced by
// the card's chain, wired as in pcie1_inventory_top / catapult_diag_top:
// goblindma_ddr_lease -> ddr_line_fast_path -> EMIF model, leases from
// ddr_multi_client_memory_service, runtime faults to ddr_runtime_fault_manager,
// the lease flush driven by goblindma_top's ln_flush. Pages 0..4094 are
// allocated to client 1; page 4095 is not (phase 5b writes into it, so the
// write error is a refused lease as on the card). DDR stalls (8i, 13a) hold
// the EMIF's waitrequest.
module goblindma_engine_tb;
    parameter int MPS = 256, RCB = 64, MRRS = 512;
    parameter int NDESC = 60;
    localparam int PERF_LAT [2] = '{40, 300};   // +perf host completion latency, 250 MHz cycles
    parameter int KO_CPLH = 195, KO_CPLD = 773;   // HIP completion buffer (BFM default; small values make it bind)
    localparam int TIMEOUT_TICKS = 300, TICK_LOG2 = 4;   // 300 x 16 x 5 ns = 24 us
    localparam int AVM_TIMEOUT = 64;                     // BAR0 response timeout, 125 MHz cycles

    logic clk250 = 0, clk200 = 0, clk125 = 0;
    always #2 clk250 = ~clk250;
    always #2.5 clk200 = ~clk200;
    always #4 clk125 = ~clk125;
    logic rst = 1;
    wire rst_n = !rst;
    // dut_rst: a link-level reset of goblindma_top only (the HIP model stays
    // up), the v1.5 recovery for hard faults and quarantine exhaustion.
    logic dut_rst = 0;
    wire dut_rst_n = !rst && !dut_rst;

    // ------------------------------------------------------------ HIP model
    logic [255:0] rx_st_data, tx_st_data;
    logic rx_st_sop, rx_st_eop, rx_st_valid, rx_st_err, rx_st_ready, rx_st_mask;
    logic [1:0] rx_st_empty, tx_st_empty;
    logic [7:0] rx_st_bar;
    logic tx_st_sop, tx_st_eop, tx_st_valid, tx_st_err, tx_st_ready;
    logic [3:0] tl_cfg_add; logic [31:0] tl_cfg_ctl;
    logic [7:0] ko_h; logic [11:0] ko_d;
    logic app_msi_req, app_msi_ack; logic [4:0] app_msi_num;
    logic cpl_pending;
    goblindma_hip_bfm #(.MPS_BYTES(MPS), .MRRS_BYTES(MRRS), .RCB_BYTES(RCB), .KO_CPLH(KO_CPLH), .KO_CPLD(KO_CPLD)) bfm (
        .clk(clk250), .rst, .rx_st_data, .rx_st_sop, .rx_st_eop, .rx_st_valid, .rx_st_err,
        .rx_st_empty, .rx_st_bar, .rx_st_ready, .rx_st_mask,
        .tx_st_data, .tx_st_sop, .tx_st_eop, .tx_st_valid, .tx_st_err,
        .tx_st_empty, .tx_st_ready, .tl_cfg_add, .tl_cfg_ctl,
        .ko_cpl_spc_header(ko_h), .ko_cpl_spc_data(ko_d), .app_msi_req, .app_msi_ack);

    // ------------------------------------------------------------ goblindma_top
    wire ln_valid, ln_write, ln_rready, ln_flush;
    wire [25:0] ln_addr; wire [511:0] ln_wdata; wire [63:0] ln_be;
`ifdef GOBLINDMA_TB_REAL_DDR
    wire ln_ready, ln_rvalid, ln_wdone, ln_werr; wire [511:0] ln_rdata; wire [3:0] ln_rerr;
`else
    logic ln_ready = 0;
    logic ln_rvalid = 0, ln_wdone = 0, ln_werr = 0; logic [511:0] ln_rdata; logic [3:0] ln_rerr = 0;
`endif
    wire [15:0] avm_address; wire avm_read, avm_write; wire [31:0] avm_writedata; wire [3:0] avm_byteenable;
    logic [31:0] avm_readdata; logic avm_readdatavalid = 0, avm_waitrequest = 1;
    // Phase C sequencer input (driven by phase 14)
    logic [1:0] seq_valid = 2'b00, sink_ready = 2'b11;
    logic [319:0] seq_desc = '0; logic [211:0] seq_id = '0; logic [3:0] seq_grant = '0;
    wire [1:0] seq_ready, sink_valid; wire [271:0] sink_rec;
    // Platform event-pending level (phase 15), driven on clk125 like platform_control
    logic platform_event = 1'b0;

    logic role_valid=0, role_write=0, role_flush=0, role_rready=1;
    wire role_ready, role_rvalid, role_wdone, role_werr, role_draining;
    logic [25:0] role_addr=26'h3000000;
    logic [511:0] role_wdata;
    wire [511:0] role_rdata;
    wire [3:0] role_rerr;
    wire ln_role;
    int role_checks=0, role_reports=0, role_dma_flush_lines=0;
    int role_issued=0, role_read_reports=0, role_write_reports=0;
    logic [511:0] role_read_snapshot;
    logic [3:0] role_error_snapshot;
    logic role_write_error_snapshot;
    always @(posedge clk200) begin
        if (role_valid && role_ready) role_issued++;
        if (role_rvalid && role_rready) begin
            role_read_reports++; role_read_snapshot=role_rdata; role_error_snapshot=role_rerr;
        end
        if (role_wdone || role_werr) begin
            role_write_reports++; role_write_error_snapshot=role_werr;
        end
    end
    always @(posedge clk200) if (role_flush && ln_valid && ln_ready && !ln_role) role_dma_flush_lines++;
    goblindma_top #(.TICK_LOG2(TICK_LOG2), .TIMEOUT_TICKS(TIMEOUT_TICKS), .AVM_TIMEOUT(AVM_TIMEOUT)) top (
        .clk250, .rst250_n(dut_rst_n), .clk200, .rst200_n(dut_rst_n), .clk125, .rst125_n(dut_rst_n),
        .rx_st_data, .rx_st_sop, .rx_st_eop, .rx_st_valid,
        .rx_st_err, .rx_st_empty, .rx_st_bar, .rx_st_ready, .rx_st_mask,
        .tx_st_data, .tx_st_sop, .tx_st_eop, .tx_st_valid, .tx_st_err, .tx_st_empty, .tx_st_ready,
        .tl_cfg_add, .tl_cfg_ctl,
        .tx_cred_datafcp(12'h0), .tx_cred_datafcnp(12'h0), .tx_cred_datafccp(12'h0),
        .tx_cred_hdrfcp(8'h0), .tx_cred_hdrfcnp(8'h0), .tx_cred_hdrfccp(8'h0),
        .tx_cred_fchipcons(6'h0), .tx_cred_fcinfinite(6'h0),
        .ko_cpl_spc_header(ko_h), .ko_cpl_spc_data(ko_d), .rxfc_cplbuf_ovf(1'b0),
        .cpl_pending, .app_msi_req, .app_msi_ack, .app_msi_num,
        .ln_role, .ln_role_refused(1'b0),
        .role_valid, .role_write, .role_flush, .role_ready, .role_draining, .role_stall(),
        .role_addr, .role_wdata, .role_be(64'hffffffffffffffff),
        .role_rvalid, .role_rready, .role_rdata, .role_rerr, .role_wdone, .role_werr,
        .role_lookups(), .role_refusals(),
        .ln_valid, .ln_ready, .ln_write, .ln_addr, .ln_wdata, .ln_be, .ln_rvalid, .ln_rready,
        .ln_rdata, .ln_rerr, .ln_wdone, .ln_werr, .ln_flush,
        .seq_valid, .seq_ready, .seq_desc, .seq_id, .seq_grant, .sink_valid, .sink_ready, .sink_rec,
        .avm_address, .avm_read, .avm_write, .avm_writedata, .avm_byteenable,
        .avm_readdata, .avm_readdatavalid, .avm_waitrequest, .platform_event,
        .ext_stats(64'h0000_0002_0001_0000),
        // ECC snapshot: word k = 0xECC0_0130 + k, reader status = 0x0001_0007.
        .ecc_stats({32'h0001_0007, 32'hecc0_0134, 32'hecc0_0133, 32'hecc0_0132,
                    32'hecc0_0131, 32'hecc0_0130}));
    // Internal views used only to pace the bench (never as pass criteria
    // where a register exists).
    wire [7:0] cpl_spc_header = top.core.cpl_spc_header;
    wire cfg_bme = top.core.cfg_bme;
    wire engine_idle = top.engine_idle;
    wire [5:0] tags_quarantined = top.tags_quarantined;

    int errors = 0;
    task automatic err(input string m); errors++; $display("[%0t] TB ERROR: %s", $time, m); endtask
    function automatic logic [31:0] pattern(input longint dw);
        logic [63:0] x = 64'(dw) * 64'h9e3779b97f4a7c15;
        return x[63:32] ^ x[31:0];
    endfunction
    function automatic logic [511:0] ddr_pattern(input longint line);
        logic [511:0] v;
        for (int i = 0; i < 16; i++) v[32*i +: 32] = pattern(64'h7000_0000_0000 + line * 16 + i);
        return v;
    endfunction

    // ------------------------------------------------------------ DDR model
    logic [511:0] ddr [longint];
    longint bad_line_lo = -1, bad_line_hi = -1;
    typedef struct { logic [511:0] d; logic [3:0] e; int due; } rresp_t;
    rresp_t rq_q[$];
    int wd_due[$]; bit wd_bad[$];
    int cyc = 0, ddr_writes = 0, ddr_reads = 0;
    bit ddr_fast = 0;   // +perf: DDR accepts every cycle
    bit ddr_drop_acks = 0;   // writes are taken but never acknowledged (DDR watchdog test)
    bit ddr_hold = 0;        // DDR takes no line (a line stays offered)
    function automatic logic [511:0] ddr_read(input longint line);
        return ddr.exists(line) ? ddr[line] : ddr_pattern(line);
    endfunction
`ifdef GOBLINDMA_TB_REAL_DDR
    // ---------------- the card's DDR chain (AFI clock = clk200, AFI reset = rst)
    localparam integer RP = 4096, RPW = 12;   // pages (16 MiB), page address bits
    wire afi_reset_n = !rst;
    reg  startup_qualified = 0, real_ddr_ready = 0;
    reg  [1:0] client_allocate_valid = 0, client_allocation_ready = 0;
    wire [1:0] client_allocate_ready, client_allocation_valid;
    wire client_allocation_success; wire [RPW-1:0] client_allocation_page; wire exhausted;
    wire service_retire_ready, runtime_retire_valid, runtime_retire_ready;
    wire [RPW-1:0] runtime_retire_page;
    assign runtime_retire_ready = service_retire_ready;
    wire retirement_notice_valid, retire_done_valid; wire [RPW-1:0] retirement_notice_page, retire_done_page;
    wire [1:0] client_request_ready, client_response_valid;
    wire [1023:0] client_response_readdata; wire [7:0] client_response_error;
    wire service_fault_valid, service_fault_ready; wire [RPW-1:0] service_fault_page;
    wire svc_read, svc_write, svc_waitrequest, svc_readdatavalid;
    wire [RPW+5:0] svc_address; wire [511:0] svc_writedata, svc_readdata; wire [63:0] svc_byteenable;
    wire [3:0] svc_readdata_error;
    wire map_ready; wire [RPW:0] bad_page_count, usable_page_count, allocated_page_limit;
    wire map_probe_ready, map_probe_response_valid, map_probe_bad;
    wire retirement_barrier_active, line_drained, line_fast_fault_pending;
    wire admission_valid, admission_ready, admission_response_valid, admission_response_ok;
    wire [19:0] admission_page; wire [RPW-1:0] admission_response_page;
    wire [15:0] admission_id, admission_response_id;
    wire [31:0] admission_response_generation_gray, admission_generation_gray;
    ddr_multi_client_memory_service #(
        .PAGE_COUNT(RP), .PAGE_ADDR_WIDTH(RPW), .COUNT_WIDTH(RPW + 1),
        .WORD_ADDR_WIDTH(RPW + 6), .CLIENT_COUNT(2)
    ) memory_service (
        .clk(clk200), .reset_n(afi_reset_n), .startup_qualified(startup_qualified),
        .client_allocate_valid(client_allocate_valid), .client_allocate_ready(client_allocate_ready),
        .client_allocation_valid(client_allocation_valid), .client_allocation_ready(client_allocation_ready),
        .client_allocation_success(client_allocation_success),
        .client_allocation_page(client_allocation_page), .exhausted(exhausted),
        .retire_valid(runtime_retire_valid), .retire_ready(service_retire_ready),
        .retire_page(runtime_retire_page),
        .retirement_notice_valid(retirement_notice_valid), .retirement_notice_ready(1'b1),
        .retirement_notice_page(retirement_notice_page),
        .retire_done_valid(retire_done_valid), .retire_done_page(retire_done_page),
        .client_request_valid(2'b00), .client_request_ready(client_request_ready),
        .client_request_write(2'b00), .client_request_page({2*RPW{1'b0}}),
        .client_request_word_in_page(12'd0), .client_request_writedata(1024'd0),
        .client_request_byteenable({128{1'b1}}),
        .client_response_valid(client_response_valid), .client_response_ready(2'b11),
        .client_response_readdata(client_response_readdata), .client_response_error(client_response_error),
        .runtime_fault_valid(service_fault_valid), .runtime_fault_ready(service_fault_ready),
        .runtime_fault_page(service_fault_page),
        .memory_read(svc_read), .memory_write(svc_write), .memory_address(svc_address),
        .memory_writedata(svc_writedata), .memory_byteenable(svc_byteenable),
        .memory_waitrequest(svc_waitrequest), .memory_readdatavalid(svc_readdatavalid),
        .memory_readdata(svc_readdata), .memory_readdata_error(svc_readdata_error),
        .map_ready(map_ready), .bad_page_count(bad_page_count),
        .usable_page_count(usable_page_count), .allocated_page_limit(allocated_page_limit),
        .map_probe_valid(1'b0), .map_probe_ready(map_probe_ready), .map_probe_page({RPW{1'b0}}),
        .map_probe_response_valid(map_probe_response_valid), .map_probe_bad(map_probe_bad),
        .retirement_barrier_active(retirement_barrier_active),
        .external_drained(line_drained), .external_hold(line_fast_fault_pending),
        .admission_valid(admission_valid), .admission_ready(admission_ready),
        .admission_page(admission_page[RPW-1:0]), .admission_id(admission_id),
        .admission_response_valid(admission_response_valid),
        .admission_response_page(admission_response_page),
        .admission_response_id(admission_response_id),
        .admission_response_ok(admission_response_ok),
        .admission_response_generation_gray(admission_response_generation_gray),
        .admission_generation_gray(admission_generation_gray));
    wire runtime_fault_valid, runtime_fault_ready; wire [19:0] runtime_fault_page;
    wire runtime_retired_valid; wire [RPW-1:0] runtime_retired_page; wire runtime_fault_busy, runtime_fault_failed;
    ddr_runtime_fault_manager #(.PAGE_ADDR_WIDTH(RPW), .TIMEOUT_CYCLES(2000)) fault_manager (
        .clk(clk200), .reset_n(afi_reset_n),
        .fault_valid(runtime_fault_valid), .fault_ready(runtime_fault_ready),
        .fault_page(runtime_fault_page[RPW-1:0]),
        .retire_valid(runtime_retire_valid), .retire_ready(runtime_retire_ready),
        .retire_page(runtime_retire_page),
        .retire_done_valid(retire_done_valid), .retire_done_page(retire_done_page),
        .retired_valid(runtime_retired_valid), .retired_ready(1'b1),
        .retired_page(runtime_retired_page),
        .busy(runtime_fault_busy), .failed(runtime_fault_failed));
    wire d_valid, d_ready, d_write, d_lease_ok; wire [31:0] d_gen; wire [19:0] d_page; wire [5:0] d_line;
    wire [511:0] d_writedata; wire [63:0] d_byteenable;
    wire dr_valid, dr_ready; wire [511:0] dr_readdata; wire [3:0] dr_error;
    wire d_wc, d_we; wire [3:0] d_wcode; wire [15:0] lease_lookups, lease_refusals; wire lease_draining;
    goblindma_ddr_lease lease (
        .ln_role(1'b0), .role_refused(),
        .clk(clk200), .reset_n(afi_reset_n), .flush(ln_flush),
        .ln_valid, .ln_ready, .ln_write, .ln_addr, .ln_wdata, .ln_be,
        .ln_rvalid, .ln_rready, .ln_rdata, .ln_rerr, .ln_wdone, .ln_werr,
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
        .lookups(lease_lookups), .refusals(lease_refusals), .draining(lease_draining));
    wire mem_read, mem_write; wire [25:0] mem_address; wire [511:0] mem_writedata; wire [63:0] mem_byteenable;
    reg  mem_waitrequest = 1, mem_readdatavalid = 0; reg [511:0] mem_readdata = 0; reg [3:0] mem_readdata_error = 0;
    ddr_line_fast_path #(.PAGE_COUNT(RP), .PAGE_ADDR_WIDTH(20), .TRACK_DEPTH_LOG2(9)) fast (
        .clk(clk200), .reset_n(afi_reset_n),
        .startup_qualified(startup_qualified), .map_ready(map_ready),
        .retirement_barrier_active(retirement_barrier_active),
        .allocated_page_limit({{(20 - RPW){1'b0}}, allocated_page_limit}),
        .generation_gray(admission_generation_gray),
        .req_valid(d_valid), .req_ready(d_ready), .req_write(d_write),
        .req_lease_ok(d_lease_ok), .req_generation_gray(d_gen), .req_page(d_page),
        .req_line(d_line), .req_writedata(d_writedata), .req_byteenable(d_byteenable),
        .resp_valid(dr_valid), .resp_ready(dr_ready), .resp_readdata(dr_readdata), .resp_error(dr_error),
        .write_complete(d_wc), .write_error(d_we), .write_error_code(d_wcode),
        .svc_read(svc_read), .svc_write(svc_write), .svc_address({{(20 - RPW){1'b0}}, svc_address}),
        .svc_writedata(svc_writedata), .svc_byteenable(svc_byteenable),
        .svc_waitrequest(svc_waitrequest), .svc_readdatavalid(svc_readdatavalid),
        .svc_readdata(svc_readdata), .svc_readdata_error(svc_readdata_error),
        .mem_read(mem_read), .mem_write(mem_write), .mem_address(mem_address),
        .mem_writedata(mem_writedata), .mem_byteenable(mem_byteenable),
        .mem_waitrequest(mem_waitrequest), .mem_readdatavalid(mem_readdatavalid),
        .mem_readdata(mem_readdata), .mem_readdata_error(mem_readdata_error),
        .svc_fault_valid(service_fault_valid), .svc_fault_ready(service_fault_ready),
        .svc_fault_page({{(20 - RPW){1'b0}}, service_fault_page}),
        .fault_valid(runtime_fault_valid), .fault_ready(runtime_fault_ready),
        .fault_page(runtime_fault_page),
        .fast_fault_pending(line_fast_fault_pending), .drained(line_drained));
    // EMIF model: stores into the bench's ddr[] (so the data checks are
    // unchanged), reads in order after 6..30 cycles (fixed 12 with +perf),
    // random and bursty waitrequest; a stall (8i, 13a) holds waitrequest high. A bad line
    // returns a non-fatal read error (4) with zero data.
    int q_due[$]; logic [511:0] q_data[$]; logic [3:0] q_err[$]; int last_due = 0;
    int emif_burst = 0;
    always @(posedge clk200) begin : emif_model
        cyc <= cyc + 1;
        if (afi_reset_n && (mem_read || mem_write) && !mem_waitrequest) begin
            automatic longint line = longint'(mem_address);
            automatic bit bad = line >= bad_line_lo && line <= bad_line_hi;
            if (mem_write) begin
                if (mem_byteenable != {64{1'b1}}) err("partial line byte enables at the EMIF");
                ddr[line] = mem_writedata;
            end else begin
                automatic int due = cyc + (ddr_fast ? 12 : 6 + $urandom % 25);
                if (due <= last_due) due = last_due + 1;
                last_due = due;
                q_due.push_back(due); q_data.push_back(bad ? 512'd0 : ddr_read(line)); q_err.push_back(bad ? 4'h4 : 4'h0);
            end
        end
        mem_readdatavalid <= 1'b0;
        if (q_due.size() != 0 && q_due[0] <= cyc) begin
            mem_readdatavalid <= 1'b1; mem_readdata <= q_data[0]; mem_readdata_error <= q_err[0];
            void'(q_due.pop_front()); void'(q_data.pop_front()); void'(q_err.pop_front());
        end
        // Bursts as DDR refresh and controller housekeeping cause: about one
        // stall of 16..271 cycles per 400 cycles. They let H2C writes fill the
        // lease adapter while a C2H read waits with nothing outstanding.
        if (emif_burst != 0) emif_burst <= emif_burst - 1;
        else if (!ddr_fast && ($urandom % 400) == 0) emif_burst <= 16 + $urandom % 256;
        mem_waitrequest <= !afi_reset_n || ddr_hold || ddr_drop_acks || emif_burst != 0 ||
                           (!ddr_fast && ($urandom % 100) < 15);
    end
    // Fast-path lines are counted where they are accepted: at the fast path's
    // command stage (ddr_emif_command_stage), one or two clocks before the EMIF.
    always @(posedge clk200) if (afi_reset_n && fast.issue_go) begin
        if (fast.b_write) ddr_writes++; else ddr_reads++;
    end
    always @(posedge clk200) if (afi_reset_n && runtime_fault_valid)
        err($sformatf("runtime DDR fault on page %0d", runtime_fault_page));
    // Startup: map ready, qualified, then pages 0..RP-2 to client 1 in order.
    initial begin
        wait (afi_reset_n && map_ready);
        @(negedge clk200); startup_qualified = 1;
        for (int p = 0; p < RP - 1; p++) begin
            @(negedge clk200); client_allocate_valid = 2'b10;
            #0.1; while (!client_allocate_ready[1]) begin @(negedge clk200); #0.1; end
            @(posedge clk200); #0.1;
            @(negedge clk200); client_allocate_valid = 2'b00;
            while (!client_allocation_valid[1]) @(negedge clk200);
            if (!client_allocation_success || client_allocation_page != RPW'(p))
                err($sformatf("allocation %0d: success %b page %0d", p, client_allocation_success, client_allocation_page));
            client_allocation_ready[1] = 1;
            @(posedge clk200); #0.1;
            @(negedge clk200); client_allocation_ready[1] = 0;
        end
        real_ddr_ready = 1;
        $display("real DDR chain ready: %0d pages allocated to the DMA client", RP - 1);
    end
`else
    always @(posedge clk200) begin : ddr_model
        rresp_t r;
        cyc <= cyc + 1;
        ln_ready <= !ddr_hold && (ddr_fast || ($urandom % 5) != 0);
        ln_wdone <= 0; ln_werr <= 0;
        if (dut_rst_n && ln_valid && ln_ready) begin
            automatic longint line = longint'(ln_addr);
            automatic bit bad = line >= bad_line_lo && line <= bad_line_hi;
            if (ln_be != {64{1'b1}}) err("partial line byte enables");
            if (ln_write) begin
                ddr_writes++;
                if (!bad) ddr[line] = ln_wdata;
                if (!ddr_drop_acks) begin wd_due.push_back(cyc + 5 + $urandom % 20); wd_bad.push_back(bad); end
            end else begin
                ddr_reads++;
                r.d = bad ? 512'd0 : ddr_read(line); r.e = bad ? 4'h4 : 4'h0; r.due = cyc + 8 + $urandom % 30;
                rq_q.push_back(r);
            end
        end
        if (wd_due.size() != 0 && wd_due[0] <= cyc) begin
            void'(wd_due.pop_front());
            if (wd_bad.pop_front()) ln_werr <= 1; else ln_wdone <= 1;
        end
        if (ln_rvalid && ln_rready) ln_rvalid <= 0;
        if ((!ln_rvalid || ln_rready) && rq_q.size() != 0 && rq_q[0].due <= cyc) begin
            r = rq_q.pop_front();
            ln_rvalid <= 1; ln_rdata <= r.d; ln_rerr <= r.e;
        end
        if (dut_rst) begin   // the platform's lease flush drops in-flight DDR work on a link reset
            rq_q.delete(); wd_due.delete(); wd_bad.delete();
            ln_rvalid <= 0; ln_wdone <= 0; ln_werr <= 0;
        end
    end
`endif

    // A channel offers a DDR line only while its data mover runs (S_DATA, or
    // S_FAULT where handshakes finish). An offer left behind when a channel
    // leaves S_DATA would be taken by the line port without being counted.
    always @(posedge clk200) if (dut_rst_n) begin
        // v1.5: lines only in DATA or FAULT; Phase C overlap (H2C with
        // prefetch) releases in every state, but never stopped or in reset
        if (top.core.eng.g_ch[0].ch.ln_valid && (top.core.eng.g_ch[0].ch.ov
                ? (top.core.eng.g_ch[0].ch.state inside {4'd8, 4'd9})
                : !(top.core.eng.g_ch[0].ch.state inside {4'd6, 4'd10})))
            err($sformatf("ch0 offers a DDR line in state %0d", top.core.eng.g_ch[0].ch.state));
        if (top.core.eng.g_ch[1].ch.ln_valid && !(top.core.eng.g_ch[1].ch.state inside {4'd6, 4'd10}))
            err($sformatf("ch1 offers a DDR line in state %0d", top.core.eng.g_ch[1].ch.state));
    end

    // ------------------------------------------------------------ BAR0 Avalon-MM slave model
    // 0x0000-0x3fff: memory, random waitrequest, read latency 1..12.
    // 0x4000-0x4fff: accepts reads, answers after 2 x AVM_TIMEOUT (late).
    // 0x5000-0x5fff: waitrequest stuck high (never accepts).
    logic [31:0] avm_mem [4096];
    typedef struct { logic [31:0] d; int due; } avr_t;
    avr_t avr_q[$];
    int avm_cyc = 0, avm_reads = 0, avm_writes = 0, avm_late = 0;
    initial for (int i = 0; i < 4096; i++) avm_mem[i] = pattern(64'h5000_0000 + i);
    always @(posedge clk125) begin : avm_model
        avr_t r;
        avm_cyc <= avm_cyc + 1;
        avm_readdatavalid <= 0;
        if ((avm_read || avm_write) && !avm_waitrequest) begin
            if (avm_byteenable != 4'hf) err("BAR0 byteenable not 1111");
            if (avm_address[1:0] != 0) err("BAR0 address not DW aligned");
            if (avm_write) begin
                avm_writes++;
                if (avm_address < 16'h4000) avm_mem[avm_address[13:2]] = avm_writedata;
            end else begin
                avm_reads++;
                r.d = avm_address < 16'h4000 ? avm_mem[avm_address[13:2]] : 32'h1a7e_0000 | 32'(avm_address);
                r.due = avm_cyc + (avm_address < 16'h4000 ? 1 + $urandom % 12 : 2 * AVM_TIMEOUT);
                if (avm_address >= 16'h4000) avm_late++;
                avr_q.push_back(r);
            end
        end
        if (avr_q.size() != 0 && avr_q[0].due <= avm_cyc) begin
            r = avr_q.pop_front();
            avm_readdatavalid <= 1; avm_readdata <= r.d;
        end
        avm_waitrequest <= (avm_address >= 16'h5000 && avm_address < 16'h6000) ? 1'b1 : ($urandom % 3 == 0);
    end

    // ------------------------------------------------------------ MMIO helpers (BAR2 unless stated)
    localparam int R_EVT = 'h06c;
    localparam int R_CTRL = 'h010, R_STATUS = 'h014, R_STRAY = 'h018, R_CTRL_CNT = 'h01c,
                   R_EDGE_LO = 'h020, R_TIMEOUTS = 'h034, R_FEATURES = 'h038, R_RESET_STATUS = 'h03c,
                   R_DDR_LINES = 'h040, R_LEASE = 'h04c, R_FASTPATH = 'h050, R_ECC = 'h054;
    function automatic int chr(input int ch, input int off); return 'h100 + 'h40 * ch + off; endfunction
    task automatic wr(input int off, input logic [31:0] v); bfm.mmio_write32(1'b1, off, v); endtask
    task automatic rd(input int off, output logic [31:0] v);
        logic [31:0] d [16]; bit ca;
        bfm.mmio_read(1'b1, off, 1, 4'hf, 4'h0, d, ca);
        if (ca) err($sformatf("BAR2 read 0x%0h: Completer Abort", off));
        v = d[0];
    endtask
    function automatic logic [31:0] ctrl_word(input logic [1:0] en, input logic [1:0] rst_ch, input bit eng);
        return {15'd0, eng, 6'd0, rst_ch, 6'd0, en};
    endfunction
    logic [1:0] enables = 2'b00;
    task automatic err_code(input int ch, output int code);
        logic [31:0] v; rd(chr(ch, 'h28), v); code = int'(v[2:0]);
    endtask
    task automatic expect_err(input int ch, input int code, input string what);
        int c; err_code(ch, c);
        if (c != code) err($sformatf("%s: ch%0d ERROR code %0d, expected %0d", what, ch, c, code));
    endtask
    // FAULT (+0x34): [3:0] code, [7:4] state, [8] hard, [31:16] cookie
    task automatic expect_fault(input int ch, input int code, input bit hard, input string what);
        logic [31:0] v; rd(chr(ch, 'h34), v);
        if (int'(v[3:0]) != code || (code != 0 && v[8] != hard))
            err($sformatf("%s: ch%0d FAULT %h, expected code %0d hard %0d", what, ch, v, code, hard));
    endtask

    // ------------------------------------------------------------ host driver
    localparam longint SQ0 = 64'h8000_0000, SQ1 = 64'h8000_1000, CQ0 = 64'h8000_2000, CQ1 = 64'h12_8000_3000;
    typedef struct { longint host; longint card; int len; int flags; int cookie; bit expect_bad; int expect_status; bit expect_cookie0; } desc_t;
    desc_t sub [2][$];        // submitted, not yet completed
    int sq_tail_h [2], cq_head_h [2], cq_phase_h [2], completed [2], cookie_n = 1;
`ifdef GOBLINDMA_TB_REAL_DDR
    longint h2c_src = 64'h12_0000_0000, c2h_dst = 64'h9000_0000, card_h2c = 64'h0001_0000, card_c2h = 64'h0080_0000;
`else
    longint h2c_src = 64'h12_0000_0000, c2h_dst = 64'h9000_0000, card_h2c = 64'h0100_0000, card_c2h = 64'h0400_0000;
`endif
    logic [31:0] written_host [longint];

    task automatic hw(input longint byte_addr, input logic [31:0] v);
        bfm.host_mem[byte_addr >> 2] = v;
    endtask
    task automatic set_reg_sq_tail(input int ch, input int v); wr(chr(ch, 'h20), 32'(v)); endtask
    task automatic set_reg_cq_head(input int ch, input int v); wr(chr(ch, 'h24), 32'(v)); endtask

    bit hold_db = 0;   // submit() leaves the doorbell to ring()
    task automatic ring(input int ch); set_reg_sq_tail(ch, sq_tail_h[ch]); endtask
    task automatic submit(input int ch, input desc_t d);
        longint a = (ch ? SQ1 : SQ0) + 32 * sq_tail_h[ch];
        hw(a, d.host[31:0]); hw(a + 4, d.host[63:32]);
        hw(a + 8, d.card[31:0]); hw(a + 12, d.card[63:32]);
        hw(a + 16, 32'(d.len)); hw(a + 20, {16'(d.cookie), 16'(d.flags)});
        hw(a + 24, 0); hw(a + 28, 0);
        sub[ch].push_back(d);
        sq_tail_h[ch] = (sq_tail_h[ch] + 1) % 16;
        if (!hold_db) set_reg_sq_tail(ch, sq_tail_h[ch]);
    endtask

    function automatic desc_t new_desc(input int ch, input int len, input bit irq);
        desc_t d;
        d.len = len; d.flags = irq; d.cookie = cookie_n++; d.expect_bad = 0; d.expect_status = 0; d.expect_cookie0 = 0;
        if (ch == 0) begin
            d.host = h2c_src; d.card = card_h2c;
            h2c_src += ((len + 4095) / 4096) * 4096 + 4096 * ($urandom % 2);
            card_h2c += ((len + 4095) / 4096) * 4096;
`ifdef GOBLINDMA_TB_REAL_DDR
            if (card_h2c + 262144 > 64'h0080_0000) card_h2c = 64'h0001_0000;   // H2C pages 16..2047
`endif
        end else begin
            d.host = c2h_dst; d.card = card_c2h;
            c2h_dst += ((len + 4095) / 4096) * 4096;
            card_c2h += ((len + 4095) / 4096) * 4096;
`ifdef GOBLINDMA_TB_REAL_DDR
            if (card_c2h + 262144 > 64'h00FF_E000) card_c2h = 64'h0080_0000;   // C2H pages 2048..4093
`endif
        end
        return d;
    endfunction

    // Data checks for a completed descriptor.
    task automatic check_data(input int ch, input desc_t d);
        for (int off = 0; off < d.len; off += 64) begin
            longint line = (d.card + off) >> 6;
            logic [511:0] v = ddr_read(line);
            for (int w = 0; w < 16; w++) begin
                longint hdw = (d.host + off) / 4 + w;
                logic [31:0] h = bfm.host_read(hdw);
                if (v[32*w +: 32] !== h) begin
                    err($sformatf("ch%0d cookie %0d data at +%0d DW %0d: card %h host %h", ch, d.cookie, off, w, v[32*w +: 32], h));
                    return;
                end
            end
        end
    endtask

    // Poll one CQ entry; returns 1 when an entry was consumed.
    function automatic bit cq_ready(input int ch);
        longint a = (ch ? CQ1 : CQ0) + 16 * cq_head_h[ch];
        logic [31:0] dw2 = bfm.host_read((a + 8) >> 2);
        return dw2[16] == cq_phase_h[ch][0];
    endfunction
    task automatic consume(input int ch);
        longint a = (ch ? CQ1 : CQ0) + 16 * cq_head_h[ch];
        logic [31:0] dw0 = bfm.host_read(a >> 2), dw1 = bfm.host_read((a + 4) >> 2), dw2 = bfm.host_read((a + 8) >> 2);
        desc_t d;
        if (sub[ch].size() == 0) begin err($sformatf("ch%0d CQ entry with nothing submitted", ch)); return; end
        d = sub[ch].pop_front();
        if (dw1[15:0] != (d.expect_cookie0 ? 16'd0 : 16'(d.cookie))) err($sformatf("ch%0d cookie %0d, expected %0d", ch, dw1[15:0], d.cookie));
        if (int'(dw1[31:16]) != d.expect_status) err($sformatf("ch%0d cookie %0d status %0d, expected %0d", ch, d.cookie, dw1[31:16], d.expect_status));
        if (d.expect_status == 0 && dw0 != 32'(d.len)) err($sformatf("ch%0d cookie %0d bytes %0d, expected %0d", ch, d.cookie, dw0, d.len));
        if (dw2[15:0] != 16'((completed[ch] + 1) % 16)) err($sformatf("ch%0d sq_head %0d, expected %0d", ch, dw2[15:0], (completed[ch] + 1) % 16));
        if (d.expect_status == 0) check_data(ch, d);
        if (d.flags[0] || dw1[31:16] != 0) msi_due[ch]++;
        if (dw1[31:16] == 5) starved_seen++;
        completed[ch]++;
        cq_head_h[ch] = (cq_head_h[ch] + 1) % 16;
        if (cq_head_h[ch] == 0) cq_phase_h[ch] ^= 1;
        set_reg_cq_head(ch, cq_head_h[ch]);
    endtask

    // MSI accounting per vector (vector = channel). The edge coalesces
    // pending MSIs per vector, so the count may be lower than the number of
    // interrupting entries but never higher, and never zero when one is due.
    // Vectors 2 and 3 are free for the platform event MSI (phase 15).
    int msi_seen [2], msi_due [2], evt_seen [2];
    always @(posedge clk250) if (app_msi_req && app_msi_ack) begin
        if (app_msi_num > 3) err($sformatf("MSI on vector %0d", app_msi_num));
        else if (app_msi_num > 1) evt_seen[app_msi_num - 2]++;
        else msi_seen[app_msi_num]++;
    end
    task automatic check_msi(input string what);
        for (int ch = 0; ch < 2; ch++) begin
            if (msi_seen[ch] > msi_due[ch]) err($sformatf("%s: ch%0d %0d MSIs for %0d interrupting entries", what, ch, msi_seen[ch], msi_due[ch]));
            if (msi_due[ch] > 0 && msi_seen[ch] == 0) err($sformatf("%s: ch%0d no MSI", what, ch));
        end
    endtask

    // consume() must take no time up to its CQ head update, or a reset's
    // forget_host_ring() could run in between.
    bit consume_on = 1;
    always @(posedge clk200) begin : host_poll
        if (!rst && consume_on) for (int ch = 0; ch < 2; ch++) if (sub[ch].size() != 0 && cq_ready(ch)) begin
`ifdef GOBLINDMA_TB_REAL_DDR
            // A write is complete once the fast path's command stage accepted
            // it; the stage keeps order, so every DDR reader on the card sees
            // it, but check_data reads ddr[] (written at the EMIF) directly. An
            // empty stage at any time after the entry arrived means its lines
            // landed. Re-check the entry: a reset may have discarded it meanwhile.
            wait (fast.stage_empty || ddr_hold || ddr_drop_acks);
            if (!rst && consume_on && sub[ch].size() != 0 && cq_ready(ch)) consume(ch);
`else
            consume(ch);
`endif
        end
    end

    task automatic wait_cycles(input int n); repeat (n) @(posedge clk200); endtask
    task automatic ev_set(input bit lvl); @(posedge clk125); platform_event <= lvl; @(posedge clk125); endtask
    // wait until event vector 2+i has seen exactly n MSIs, then that no more come
    task automatic ev_wait(input int i, input int n, input string what);
        int t = 0;
        while (evt_seen[i] < n && t < 20000) begin @(posedge clk200); t++; end
        wait_cycles(500);
        if (evt_seen[i] != n) err($sformatf("%s: %0d event MSIs on vector %0d, expected %0d", what, evt_seen[i], i + 2, n));
    endtask
    task automatic wait_done(input string what);
        int t = 0;
        while ((sub[0].size() != 0 || sub[1].size() != 0) && t < 400000) begin @(posedge clk200); t++; end
        if (t >= 400000) err($sformatf("%s: descriptors outstanding h2c %0d c2h %0d (err %h)", what, sub[0].size(), sub[1].size(), top.ch_err_code));
        wait_cycles(50);
    endtask
    // Wait until only n descriptors of ch are left (the rest completed), then
    // check that no more complete: the channel stopped.
    task automatic wait_left(input int ch, input int n, input string what);
        int t = 0;
        while (sub[ch].size() > n && t < 400000) begin @(posedge clk200); t++; end
        if (t >= 400000) err($sformatf("%s: %0d descriptors outstanding, expected %0d", what, sub[ch].size(), n));
        wait_cycles(3000);
        if (sub[ch].size() != n) err($sformatf("%s: %0d descriptors outstanding after the stop, expected %0d", what, sub[ch].size(), n));
    endtask
    // v1.5 reset protocol (docs/GOBLINDMA_CTRL.md): request, wait for the
    // generation in RESET_STATUS to change (the card is quiescent), discard
    // the host's record of every descriptor still outstanding (the card posts
    // no entry for them), re-initialise the CQ, then release the request.
    int ACK_POLLS = 3000;
    task automatic gen_read(input int sel, output int g);   // sel 0/1 channel, 2 engine
        logic [31:0] v; rd(R_RESET_STATUS, v); g = int'((v >> (4 * sel)) & 32'hf);
    endtask
    task automatic gen_wait(input int sel, input int g0, input string what, output bit acked);
        int g, t = 0;
        do begin gen_read(sel, g); t++; end while (g == g0 && t < ACK_POLLS);
        acked = g != g0;
        if (acked && g != ((g0 + 1) & 15)) err($sformatf("%s: generation %0d -> %0d", what, g0, g));
    endtask
    task automatic forget_host_ring(input int ch);
        sub[ch].delete();
        for (int i = 0; i < 64; i++) hw((ch ? CQ1 : CQ0) + 4 * i, 0);
        sq_tail_h[ch] = 0; cq_head_h[ch] = 0; cq_phase_h[ch] = 1; completed[ch] = 0;
    endtask
    task automatic check_no_cq_entry(input int ch, input string what);
        logic [31:0] v; rd(chr(ch, 'h30), v);
        if (v[15:0] != 0) err($sformatf("%s: ch%0d CQ_TAIL %0d after reset", what, ch, v[15:0]));
        for (int i = 0; i < 64; i++)
            if (bfm.host_read(((ch ? CQ1 : CQ0) >> 2) + i) != 0) begin
                err($sformatf("%s: ch%0d CQ written after the reset was acknowledged", what, ch)); break;
            end
    endtask
    task automatic reset_request(input int ch, output int g0);
        gen_read(ch, g0);
        wr(R_CTRL, ctrl_word(enables, 2'(1 << ch), 1'b0));
    endtask
    task automatic reset_finish(input int ch, input int g0, input string what);
        bit acked;
        gen_wait(ch, g0, what, acked);
        if (!acked) err($sformatf("%s: ch%0d reset not acknowledged (state %0d owned %0d/%0d posted_done %b abort %b f_code %0d)",
                                  what, ch, (ch ? top.core.eng.g_ch[1].ch.state : top.core.eng.g_ch[0].ch.state), top.core.eng.owned[0], top.core.eng.owned[1],
                                  top.core.eng.posted_done, top.core.eng.ch_resetting, top.core.eng.ch_fault[25*ch +: 4]));
        forget_host_ring(ch);
        wait_cycles(200);
        check_no_cq_entry(ch, what);
        wr(R_CTRL, ctrl_word(enables, 2'b00, 1'b0));
        expect_err(ch, 0, what);
        expect_fault(ch, 0, 0, what);
    endtask
    task automatic reset_channel(input int ch);
        int g0;
        reset_request(ch, g0);
        reset_finish(ch, g0, $sformatf("ch%0d reset", ch));
    endtask

    // Engine reset: both channels abort and drain, then the engine generation
    // increments. The quarantine persists (only a link reset clears it).
    task automatic engine_reset();
        logic [31:0] v;
        int g0, c0, c1, g, q0 = tags_quarantined;
        bit acked;
        gen_read(2, g0); gen_read(0, c0); gen_read(1, c1);
        wr(R_CTRL, ctrl_word(enables, 2'b00, 1'b1));
        gen_wait(2, g0, "engine reset", acked);
        if (!acked) err("engine reset not acknowledged");
        gen_read(0, g); if (g == c0) err("engine reset did not reset channel 0");
        gen_read(1, g); if (g == c1) err("engine reset did not reset channel 1");
        for (int ch = 0; ch < 2; ch++) forget_host_ring(ch);
        wait_cycles(200);
        for (int ch = 0; ch < 2; ch++) check_no_cq_entry(ch, "engine reset");
        wr(R_CTRL, ctrl_word(enables, 2'b00, 1'b0));
        rd(R_STATUS, v);
        if (v[10:8] != 0 || v[6:4] != 0) err($sformatf("engine reset left errors: STATUS %h", v));
        if (int'(v[21:16]) < q0) err($sformatf("engine reset cleared the quarantine: %0d -> %0d", q0, v[21:16]));
    endtask

    // 2.5 line-port policy (+POLICY=0|1 +BATCH=n +IDLE=n), written while both
    // channels are disabled; a link-level reset returns it to the defaults
    // (off, 4, 8), so it is written again after one.
    int pf_mask = 0;
    // Phase C stop record (0x880 + 0x20 ch): valid, status, and the issued and
    // fetched ends relative to the retired index (SQ ring of 16).
    task automatic check_stop(input int ch, input int status, input int partial, input int retired,
                              input string what);
        check_stop_r(ch, status, partial, partial, retired, what);
    endtask
    task automatic check_stop_r(input int ch, input int status, input int pmin, input int pmax, input int retired,
                                input string what);
        logic [31:0] w0, w1, w2; int iss, fet;
        rd('h880 + 'h20 * ch, w0); rd('h884 + 'h20 * ch, w1); rd('h888 + 'h20 * ch, w2);
        if (!w0[0]) begin err($sformatf("%s: ch%0d no stop record", what, ch)); return; end
        if (int'(w0[18:16]) != status) err($sformatf("%s: ch%0d stop status %0d, expected %0d", what, ch, w0[18:16], status));
        if (retired >= 0 && int'(w1[15:0]) != retired) err($sformatf("%s: ch%0d stop retired %0d, expected %0d", what, ch, w1[15:0], retired));
        iss = (int'(w2[15:0]) - int'(w1[15:0])) & 15;
        fet = (int'(w2[31:16]) - int'(w2[15:0])) & 15;
        if (iss < pmin || iss > pmax) err($sformatf("%s: ch%0d stop issued %0d past retired, expected %0d..%0d", what, ch, iss, pmin, pmax));
        if (pf_mask[ch] ? fet > 4 : fet != 0) err($sformatf("%s: ch%0d stop fetched %0d past issued", what, ch, fet));
    endtask
    task automatic apply_policy();
        int pol, bl, il, pf; logic [31:0] v, r0;
        if (!$value$plusargs("POLICY=%d", pol)) pol = 0;
        // Phase C descriptor prefetch, channel mask (+PREFETCH=3: both)
        if (!$value$plusargs("PREFETCH=%d", pf)) pf = 0;
        pf_mask = pf;
        pol = pol | (pf << 8);
        if (!$value$plusargs("BATCH=%d", bl)) bl = 4;
        if (!$value$plusargs("IDLE=%d", il)) il = 8;
        rd('h81c, r0);
        // out of range and reserved bits: dropped and counted, value unchanged
        wr('h814, 32'd0); wr('h814, 32'd129); wr('h810, 32'h2);
        rd('h81c, v); if (v != r0 + 3) err($sformatf("policy range rejects %0d, expected %0d", v, r0 + 3));
        rd('h814, v); if (v != 32'd4 && v != 32'(bl)) err("BATCH_LINES changed by a rejected write");
        r0 = r0 + 3;
        wr('h814, 32'(bl)); wr('h818, 32'(il)); wr('h810, 32'(pol));
        rd('h810, v); if (v != 32'(pol)) err("POLICY read back");
        rd('h814, v); if (v != 32'(bl)) err("BATCH_LINES read back");
        rd('h818, v); if (v != 32'(il)) err("IDLE_LIMIT read back");
        rd('h81c, v); if (v != r0) err("policy write rejected");
    endtask

    task automatic program_rings();
        for (int ch = 0; ch < 2; ch++) begin
            automatic longint sq = ch ? SQ1 : SQ0, cq = ch ? CQ1 : CQ0;
            wr(chr(ch, 'h00), sq[31:0]); wr(chr(ch, 'h04), sq[63:32]); wr(chr(ch, 'h08), 4);
            wr(chr(ch, 'h0c), cq[31:0]); wr(chr(ch, 'h10), cq[63:32]); wr(chr(ch, 'h14), 4);
            wr(chr(ch, 'h18), 32'h100 | 32'(ch));
        end
    endtask

    // Link-level reset of the DMA (the HIP model stays up): every outstanding
    // host read is answered first so nothing arrives at the fresh edge.
    task automatic link_reset(input string what);
        logic [31:0] v;
        bfm.tx_ready_low_pct = 20; bfm.hold_new_reads = 0; ddr_drop_acks = 0;
        for (int t = 0; t < 32; t++) bfm.withhold_tag(8'(t), 0);
        while (bfm.outstanding_reads() != 0 || bfm.rxq.size() != 0) @(posedge clk250);
        wait_cycles(100);
        @(posedge clk200) dut_rst <= 1;
        for (int ch = 0; ch < 2; ch++) forget_host_ring(ch);
        wait_cycles(20);
        @(posedge clk200) dut_rst <= 0;
        while (cpl_spc_header == 0 || !cfg_bme) @(posedge clk200);
        wait_cycles(400);
        program_rings();
        apply_policy();
        enables = 2'b11;
        wr(R_CTRL, ctrl_word(enables, 2'b00, 1'b0));
        rd(R_STATUS, v);
        if (v[21:16] != 0 || v[29:24] != 32 || v[10:8] != 0 || v[6:4] != 0)
            err($sformatf("%s: link reset left STATUS %h", what, v));
        expect_fault(0, 0, 0, what); expect_fault(1, 0, 0, what);
    endtask

    // The engine starves (status 5) when no tag that will return its
    // reservation is outstanding and a request cannot be admitted: no free
    // tag, or the CplH/CplD reservations of quarantined tags leave too
    // little room (engine admission, F3: CplH = 64 B segments, CplD = 16 B).
    localparam int READ_ROWS = (MRRS >= 512 ? 512 : MRRS) / 32;
    function automatic bit will_starve(input int rows);
        int h = (rows + 1) / 2, d = rows * 2;
        return $countones(top.core.eng.alloc) == 32 || int'(top.core.eng.cplh_out) + h > int'(top.core.cpl_spc_header)
               || int'(top.core.eng.cpld_out) + d > int'(top.core.cpl_spc_data);
    endfunction
    // A follow-up H2C descriptor after quarantine: its expected outcome.
    function automatic desc_t followup(input int len);
        desc_t d = new_desc(0, len, 0);
        if (will_starve(1)) begin d.expect_status = 5; d.expect_cookie0 = 1; end
        else if (will_starve(READ_ROWS)) d.expect_status = 5;
        return d;
    endfunction
    task automatic run_followup(input string what);
        desc_t d;
        while (!engine_idle) @(posedge clk200);
        d = followup(8192);
        submit(0, d);
        wait_done(what);
        if (d.expect_status == 5) begin
            expect_err(0, 5, what);
            engine_reset();
            if (!will_starve(READ_ROWS)) err($sformatf("%s: engine reset relieved starvation (quarantine cleared)", what));
            link_reset(what);
            submit(0, new_desc(0, 8192, 0));
            submit(1, new_desc(1, 8192, 0));
            wait_done({what, " after engine reset"});
        end
    endtask

    // ------------------------------------------------------------ phase 0: registers, BAR0
    // F1: 1..16 DW reads complete with data, longer reads get CA, only 1-DW
    // full-BE writes execute. F2: BAR0 reaches the Avalon-MM slave; a slow or
    // stuck slave costs a timeout, never a missing completion, and a late
    // response is never taken as another read's data.
    logic [31:0] cfg_shadow [32];          // BAR2 0x100..0x17f as written
    function automatic logic [31:0] exp_bar2(input int off);
        if (off >= 'h100 && off < 'h180) begin
            int i = (off - 'h100) / 4, r = i % 16;
            if (r <= 6) return cfg_shadow[i] & (r == 2 || r == 5 ? 32'hf : r == 6 ? 32'h11f : 32'hffff_ffff);
            if (r == 8 || r == 9) return cfg_shadow[i] & 32'hffff;
            return 0;                       // ERROR, SQ_HEAD, CQ_TAIL: 0 before any traffic
        end
        return 0;
    endfunction
    task automatic register_phase();
        logic [31:0] v, d [16];
        bit ca;
        int mps_code = MPS == 128 ? 0 : MPS == 256 ? 1 : 2, mrrs_code = MRRS == 256 ? 1 : MRRS == 512 ? 2 : 0;
        int dropped0, ca0, to0;
        rd('h000, v); if (v != 32'h414d_4447) err($sformatf("ID %h", v));
        rd('h004, v); if (v != 32'h0001_0007) err($sformatf("VERSION %h", v));
        rd('h804, v); if (v != 32'd2) err($sformatf("EXT_VERSION %h", v));
        rd('h80c, v); if (v != 32'h3f) err($sformatf("EXT_CAPS %h", v));
        rd(R_FEATURES, v); if (v != 32'h1020_047f) err($sformatf("FEATURES %h", v));
        rd(R_RESET_STATUS, v); if (v != 0) err($sformatf("RESET_STATUS at reset %h", v));
        rd(R_LEASE, v); if (v != 32'h0001_0000) err($sformatf("LEASE (ext_stats) %h", v));
        rd(R_FASTPATH, v); if (v != 32'h0000_0002) err($sformatf("FASTPATH_STALL (ext_stats) %h", v));
        for (int k = 0; k < 5; k++) begin
            rd(R_ECC + 4 * k, v);
            if (v != 32'hecc0_0130 + k) err($sformatf("ECC CSR word %0d (ecc_stats) %h", k, v));
        end
        rd(R_ECC + 20, v); if (v != 32'h0001_0007) err($sformatf("ECC_READER (ecc_stats) %h", v));
        rd(R_EVT, v); if (v != 32'h0) err($sformatf("EVENT_MSI at reset %h", v));
        rd(R_EVT + 4, v); if (v != 32'h0) err($sformatf("past EVENT_MSI %h", v));
        rd('h008, v);
        if (v[3:0] != 2 || v[11:4] != 32 || int'(v[14:12]) != mps_code || int'(v[18:16]) != mrrs_code || !v[19])
            err($sformatf("CAPS %h (MPS code %0d, MRRS code %0d)", v, mps_code, mrrs_code));
        rd('h00c, v); if (v != 32'h20) err($sformatf("BUSDEV %h", v));
        rd(R_STATUS, v); if (v[2:0] != 3'b111 || v[29:24] != 32 || v[21:16] != 0) err($sformatf("STATUS at reset %h", v));
        rd(R_CTRL_CNT, v); dropped0 = int'(v[15:0]); ca0 = int'(v[31:16]);
        rd(R_TIMEOUTS, v); to0 = int'(v[15:0]);

        // channel configuration window: fill, then random multi-DW reads
        for (int i = 0; i < 32; i++) begin
            automatic int r = i % 16;
            cfg_shadow[i] = (r <= 6 || r == 8 || r == 9) ? $urandom : 0;
            if (r <= 6 || r == 8 || r == 9) wr('h100 + 4 * i, cfg_shadow[i]);
        end
        for (int k = 0; k < 120; k++) begin
            automatic int len = 1 + $urandom % 16;
            automatic int off = 'h100 + 4 * ($urandom % (33 - len));
            automatic logic [3:0] fbe = $urandom, lbe = (len == 1) ? 4'h0 : 4'(1 + $urandom % 15);
            if ($urandom % 4 != 0) fbe = 4'hf;
            if (len > 1 && fbe == 4'h0) fbe = 4'h8;   // First BE 0 is legal only for 1 DW
            bfm.mmio_read(1'b1, off, len, fbe, lbe, d, ca);
            if (ca) err("BAR2 multi-DW read aborted");
            for (int i = 0; i < len; i++)
                if (d[i] != exp_bar2(off + 4 * i)) begin
                    err($sformatf("BAR2 read 0x%0h+%0d DW: %h, expected %h", off, i, d[i], exp_bar2(off + 4 * i)));
                    break;
                end
        end
        // over-length reads: one Completer Abort each (the model checks the TLP)
        bfm.mmio_read(1'b1, 'h000, 17, 4'hf, 4'hf, d, ca); if (!ca) err("17 DW read not aborted");
        bfm.mmio_read(1'b0, 'h000, 64, 4'hf, 4'hf, d, ca); if (!ca) err("64 DW BAR0 read not aborted");
        // writes that must be dropped: partial BE, 2 DW
        bfm.bar_request(1'b1, 1'b1, 'h100, 1, 4'b0011, 4'b0000, 1'b0, 16);
        bfm.bar_request(1'b1, 1'b1, 'h104, 2, 4'hf, 4'hf, 1'b0, 16);
        rd('h100, v); if (v != cfg_shadow[0]) err("partial-BE write executed");
        rd('h104, v); if (v != cfg_shadow[1]) err("2-DW write executed");
        rd(R_CTRL_CNT, v);
        if (int'(v[15:0]) != dropped0 + 2 || int'(v[31:16]) != ca0 + 2)
            err($sformatf("CTRL_COUNTERS %h: dropped +%0d (2), CA +%0d (2)", v, int'(v[15:0]) - dropped0, int'(v[31:16]) - ca0));

        // BAR0: writes and 1..16 DW reads against the Avalon-MM model
        for (int k = 0; k < 60; k++) begin
            automatic int a = 4 * ($urandom % 4096);
            automatic logic [31:0] w = $urandom;
            bfm.mmio_write32(1'b0, a, w);
        end
        for (int k = 0; k < 60; k++) begin
            automatic int len = 1 + $urandom % 16;
            automatic int a = 4 * ($urandom % (4096 - len));
            bfm.mmio_read(1'b0, a, len, 4'hf, len == 1 ? 4'h0 : 4'hf, d, ca);
            if (ca) err("BAR0 read aborted");
            for (int i = 0; i < len; i++)
                if (d[i] != avm_mem[a / 4 + i]) begin
                    err($sformatf("BAR0 read 0x%0h+%0d DW: %h, expected %h", a, i, d[i], avm_mem[a / 4 + i])); break;
                end
        end
        // late slave: timeout value, then the late response must be discarded
        bfm.mmio_read(1'b0, 'h4000, 1, 4'hf, 4'h0, d, ca);
        if (d[0] != 32'hffff_ffff) err($sformatf("late BAR0 read returned %h, expected timeout value", d[0]));
        bfm.mmio_read(1'b0, 'h0040, 4, 4'hf, 4'hf, d, ca);
        for (int i = 0; i < 4; i++) if (d[i] != avm_mem['h10 + i]) err($sformatf("BAR0 read after a late response: DW %0d %h", i, d[i]));
        // stuck slave: read and write both time out
        bfm.mmio_read(1'b0, 'h5000, 2, 4'hf, 4'hf, d, ca);
        if (d[0] != 32'hffff_ffff || d[1] != 32'hffff_ffff) err("stuck BAR0 read did not time out");
        bfm.mmio_write32(1'b0, 'h5004, 32'h1234_5678);
        bfm.mmio_read(1'b0, 'h0000, 1, 4'hf, 4'h0, d, ca);
        if (d[0] != avm_mem[0]) err("BAR0 read after a stuck write");
        rd(R_TIMEOUTS, v);
        if (int'(v[15:0]) != to0 + 4) err($sformatf("BAR0_TIMEOUTS +%0d, expected 4", int'(v[15:0]) - to0));
        if (bfm.errors != 0 || errors != 0) $fatal(1, "register phase failed: tb %0d model %0d", errors, bfm.errors);
        $display("register phase ok: BAR0 reads %0d writes %0d late %0d", avm_reads, avm_writes, avm_late);
    endtask

    // ------------------------------------------------------------ Phase C sequencer input (C3)
    // Offers on the top-level port, records from the sink; every offer the
    // port takes must get exactly one record (by sequence number), accepted
    // ones in offer order, with the identity echoed.
    typedef struct { desc_t d; int seqn, ctx, epoch, job, src, grant, exp; } seq_t;   // exp -1: 0 or 6
    typedef struct { int status, bytes, seqn, job, epoch, ctx, src; } srec_t;
    seq_t seq_exp [2][$];
    srec_t sinkq [2][$];
    int seqn_n = 1;
    always @(posedge clk200) if (dut_rst_n) for (int c = 0; c < 2; c++) if (sink_valid[c] && sink_ready[c]) begin
        automatic logic [135:0] x = sink_rec[136*c +: 136];
        automatic srec_t r;
        r.bytes = int'(x[26:0]); r.status = int'(x[29:27]); r.seqn = int'(x[61:30]); r.job = int'(x[93:62]);
        r.epoch = int'(x[125:94]); r.ctx = int'(x[133:126]); r.src = int'(x[135:134]);
        sinkq[c].push_back(r);
    end
    function automatic seq_t seq_new(input int ch, input int len, input int ctx, input int epoch, input int grant);
        seq_t s;
        s.d = new_desc(ch, len, 0); s.seqn = seqn_n++; s.ctx = ctx; s.epoch = epoch; s.job = 'h10000 + s.seqn;
        s.src = 2; s.grant = grant; s.exp = 0;
        return s;
    endfunction
    // Offer until the port takes it (or max_wait cycles pass); taken offers
    // are recorded as expected.
    task automatic seq_offer(input int ch, input seq_t s, input int max_wait, output bit taken);
        int t = 0;
        @(negedge clk200);
        seq_desc[160*ch +: 160] = {16'(s.d.cookie), 16'(s.d.flags), 32'(s.d.len), s.d.card[31:0], s.d.host};
        seq_id[106*ch +: 106] = {2'(s.src), 8'(s.ctx), 32'(s.epoch), 32'(s.job), 32'(s.seqn)};
        seq_grant[2*ch +: 2] = 2'(s.grant);
        seq_valid[ch] = 1'b1;
        taken = 0;
        while (t < max_wait) begin
            if (seq_ready[ch]) begin @(posedge clk200); taken = 1; break; end
            @(negedge clk200); t++;
        end
        if (taken) begin @(negedge clk200); seq_exp[ch].push_back(s); end
        seq_valid[ch] = 1'b0;
    endtask
    task automatic seq_put(input int ch, input seq_t s);
        bit taken;
        seq_offer(ch, s, 200000, taken);
        if (!taken) err($sformatf("ch%0d sequencer offer %0d never taken", ch, s.seqn));
    endtask
    // Wait for a record per expected offer, then check them all.
    task automatic seq_settle(input int ch, input string what);
        int t = 0, k = 0;
        int acc [$];
        acc.delete();     // the simulator may keep an automatic queue across calls
        while (sinkq[ch].size() < seq_exp[ch].size() && t < 400000) begin @(posedge clk200); t++; end
        wait_cycles(300);
        if (sinkq[ch].size() != seq_exp[ch].size())
            err($sformatf("%s: ch%0d %0d sink records for %0d offers", what, ch, sinkq[ch].size(), seq_exp[ch].size()));
        foreach (seq_exp[ch][i]) begin
            automatic seq_t s = seq_exp[ch][i];
            automatic int n = 0, at = -1;
            foreach (sinkq[ch][j]) if (sinkq[ch][j].seqn == s.seqn) begin n++; at = j; end
            if (n != 1) begin err($sformatf("%s: ch%0d sequence %0d has %0d records", what, ch, s.seqn, n)); continue; end
            begin
                automatic srec_t r = sinkq[ch][at];
                if (s.exp == -1 ? !(r.status == 0 || r.status == 6) : r.status != s.exp)
                    err($sformatf("%s: ch%0d sequence %0d status %0d, expected %0d", what, ch, s.seqn, r.status, s.exp));
                if (r.bytes != (r.status == 0 ? s.d.len : 0))
                    err($sformatf("%s: ch%0d sequence %0d bytes %0d (status %0d, length %0d)", what, ch, s.seqn, r.bytes, r.status, s.d.len));
                if (r.ctx != s.ctx || r.epoch != s.epoch || r.job != s.job || r.src != s.src)
                    err($sformatf("%s: ch%0d sequence %0d identity %0d/%h/%h/%0d", what, ch, s.seqn, r.ctx, r.epoch, r.job, r.src));
                if (r.status == 0) check_data(ch, s.d);
                if (r.status != 7) acc.push_back(at);
            end
        end
        // accepted descriptors complete in offer order
        for (int i = 1; i < acc.size(); i++)
            if (acc[i] < acc[i - 1]) begin
                err($sformatf("%s: ch%0d accepted records out of order", what, ch));
                foreach (seq_exp[ch][j]) $display("  offered seq %0d", seq_exp[ch][j].seqn);
                foreach (sinkq[ch][j]) $display("  record %0d: seq %0d status %0d bytes %0d", j, sinkq[ch][j].seqn, sinkq[ch][j].status, sinkq[ch][j].bytes);
                break;
            end
        seq_exp[ch].delete(); sinkq[ch].delete();
    endtask
    task automatic grant_set(input int ch, input int g, input bit valid, input int ctx, input int epoch,
                             input longint hbase, input longint hend, input longint cbase, input longint cend);
        int b = 'h900 + 'h80 * ch + 'h20 * g;
        wr(b + 'h04, 32'(epoch));
        wr(b + 'h08, hbase[31:0]); wr(b + 'h0c, hbase[63:32]);
        wr(b + 'h10, hend[31:0]); wr(b + 'h14, hend[63:32]);
        wr(b + 'h18, 32'(cbase >> 12)); wr(b + 'h1c, 32'(cend >> 12));
        wr(b, {16'd0, 8'(ctx), 7'd0, valid});
    endtask
    task automatic chans_off();
        enables = 2'b00; wr(R_CTRL, ctrl_word(enables, 2'b00, 1'b0));
        begin logic [31:0] v; do rd(R_STATUS, v); while (v[1:0] != 2'b11); end
    endtask
    task automatic chans_on();
        enables = 2'b11; wr(R_CTRL, ctrl_word(enables, 2'b00, 1'b0));
    endtask
    task automatic seq_status(input int ch, output int recs, output int refused, output int reason);
        logic [31:0] v;
        rd('ha40 + 'h20 * ch, v); recs = int'(v[15:0]); refused = int'(v[31:16]);
        rd('ha44 + 'h20 * ch, v); reason = int'(v[18:16]);
    endtask

    task automatic role_line(input bit writing, input logic [25:0] address, input logic [511:0] data);
        int target;
        @(negedge clk200); target=role_issued+1;
        role_valid=1; role_write=writing; role_addr=address; role_wdata=data;
        // Observe a sampled handshake at the following falling edge, rather
        // than racing the arbiter's registered select on a rising edge.
        do @(negedge clk200); while (role_issued<target);
        role_valid=0;
    endtask
    task automatic role_concurrent;
        logic [511:0] value;
        int target;
        for (int n=0;n<256;n++) begin
            value=ddr_pattern(64'h4000000+n);
            target=role_write_reports+1;
            role_line(1,26'h3000000+26'(n),value);
            while (role_write_reports<target) @(negedge clk200);
            if (role_write_error_snapshot) err("role write report error");
            role_reports++;
            target=role_read_reports+1;
            role_line(0,26'h3000000+26'(n),512'd0);
            while (role_read_reports<target) @(negedge clk200);
            if (role_read_snapshot !== value || role_error_snapshot != 0) err("role concurrent read byte compare");
            role_checks++;
            if (n%64==0) begin $display("GOBLINDMA_ROLE_PROGRESS records=%0d",n+1); $fflush(); end
            repeat($urandom_range(0,7)) @(negedge clk200);
            if (n==31) begin
                // The role stops consuming with queued reads before PR flush.
                @(negedge clk200); role_rready=0;
                for (int j=0;j<16;j++) role_line(0,26'h3000000+26'(j),512'd0);
                @(negedge clk200); role_flush=1;
                repeat(200) @(negedge clk200);
                if (role_draining || role_rvalid || role_dma_flush_lines==0) err("role flush did not drain beside DMA");
                role_flush=0; role_rready=1;
            end
        end
    endtask

    int base_late, base_quar, starved_seen = 0;
    initial begin
        cq_phase_h[0] = 1; cq_phase_h[1] = 1;
        for (int i = 0; i < 64; i++) begin hw(CQ0 + 4 * i, 0); hw(CQ1 + 4 * i, 0); end
        wait_cycles(20); rst = 0;
        while (cpl_spc_header == 0 || !cfg_bme) @(posedge clk200);
        wait_cycles(400);

        // ---------------- phase 0: registers and BAR0 (F1, F2)
        register_phase();
`ifdef GOBLINDMA_TB_REAL_DDR
        wait (real_ddr_ready);
`endif

        // The register phase left random doorbell values; the driver's start
        // sequence (engine reset, acknowledged) zeroes them before enable.
        engine_reset();
        // ring programming over BAR2, then enable
        program_rings();
        apply_policy();
        if ($test$plusargs("three_clients")) begin
            logic [31:0] v, rejects;
            rd('h828,v); if(v!=4) err("role weight reset");
            rd('h81c,rejects); wr('h828,0); wr('h82c,129);
            rd('h81c,v); if(v!=rejects+2) err("weight range rejection");
            wr('h82c,8); rd('h82c,v); if(v!=8) err("C2H weight override");
            wr('h814,4); rd('h82c,v); if(v!=4) err("legacy batch did not set both DMA weights");
            wr('h828,4);
        end
        enables = 2'b11;
        wr(R_CTRL, ctrl_word(enables, 2'b00, 1'b0));
        begin
            logic [31:0] v;
            rd(chr(1, 'h0c), v); if (v != CQ1[31:0]) err("CQ1 base low read back");
            rd(chr(1, 'h10), v); if (v != CQ1[63:32]) err("CQ1 base high read back");
            wr(chr(1, 'h0c), 32'hdead_0000);   // channel enabled: dropped
            begin   // 2.5 policy: refused while channels are enabled
                logic [31:0] r0, p0;
                rd('h81c, r0); rd('h814, p0);
                wr('h814, p0 == 32'd7 ? 32'd9 : 32'd7);
                rd('h814, v); if (v != p0) err("BATCH_LINES written while channels enabled");
                rd('h81c, v); if (v != r0 + 1) err("policy write while enabled not counted");
                rd('h800, v); if (v != 32'h5835_3247) err($sformatf("EXT_ID %h", v));
            end
            rd(chr(1, 'h0c), v); if (v != CQ1[31:0]) err("ring base written while the channel was enabled");
        end
        wait_cycles(100);

        // ---------------- +perf: throughput only, no backpressure, fixed host latency
        if ($test$plusargs("perf")) begin
            ddr_fast = 1; bfm.tx_ready_low_pct = 0; bfm.cpl_delay_max = 1;
            foreach (PERF_LAT[i]) begin
                bfm.cpl_delay_base = PERF_LAT[i];
                for (int ch = 0; ch < 2; ch++) begin
                    automatic int t0 = cyc;
                    submit(ch, new_desc(ch, 262144, 0));
                    while (sub[ch].size() != 0) @(posedge clk200);
                    $display("GOBLINDMA_ENGINE_PERF %s lat250=%0d desc=262144x1 cycles200=%0d bytes_per_cycle=%0.2f gbps=%0.2f",
                             ch ? "c2h" : "h2c", PERF_LAT[i], cyc - t0, 262144.0 / (cyc - t0), 0.2 * 262144.0 / (cyc - t0));
                    t0 = cyc;
                    for (int k = 0; k < 64; k++) begin
                        while (sub[ch].size() >= 12) @(posedge clk200);
                        submit(ch, new_desc(ch, 4096, 0));
                    end
                    while (sub[ch].size() != 0) @(posedge clk200);
                    $display("GOBLINDMA_ENGINE_PERF %s lat250=%0d desc=4096x64 cycles200=%0d bytes_per_cycle=%0.2f gbps=%0.2f",
                             ch ? "c2h" : "h2c", PERF_LAT[i], cyc - t0, 262144.0 / (cyc - t0), 0.2 * 262144.0 / (cyc - t0));
                end
            end
            if (errors != 0 || bfm.errors != 0) $fatal(1, "perf failed: tb %0d model %0d", errors, bfm.errors);
            $display("GOBLINDMA_ENGINE_PERF_DONE");
            $finish;
        end

`ifndef GOBLINDMA_TB_REAL_DDR
        if ($test$plusargs("three_clients")) begin
            $display("GOBLINDMA_THREE_CLIENTS_START"); $fflush();
            fork
                role_concurrent();
                begin
                    for (int k=0;k<64;k++) begin
                        for (int ch=0;ch<2;ch++) begin
                            while (sub[ch].size()>=12) @(posedge clk200);
                            submit(ch,new_desc(ch,32768,0));
                        end
                    end
                    wait_done("three clients DMA");
                end
            join
            wait_cycles(100);
            begin
                logic [31:0] count;
                rd('h860,count); if(count!=528) err($sformatf("role line counter %0d expected 528",count));
                rd('h864,count); if(count==0) err("role wait counter did not advance");
            end
            if (role_checks!=256 || role_reports!=256 || bfm.errors || errors) $fatal(1,"three clients integration failed");
            $display("GOBLINDMA_THREE_CLIENTS_PASS role_reads=%0d role_writes=%0d dma_during_flush=%0d",role_checks,role_reports,role_dma_flush_lines);
            $finish;
        end
`endif

        // ---------------- phase 1: random descriptors on both channels
        for (int k = 0; k < NDESC; k++) begin
            for (int ch = 0; ch < 2; ch++) begin
                automatic int len = 256 * (1 + (($urandom % 4 == 0) ? $urandom % 256 : $urandom % 24));
                while (sub[ch].size() >= 12) @(posedge clk200);
                submit(ch, new_desc(ch, len, $urandom % 3 == 0));
            end
        end
        wait_done("random");
        if (errors != 0 || bfm.errors != 0) $fatal(1, "random phase failed: tb %0d model %0d", errors, bfm.errors);
        $display("random phase ok: h2c %0d c2h %0d ddr writes %0d reads %0d msi %0d", completed[0], completed[1], ddr_writes, ddr_reads, bfm.msi_count);

        check_msi("random");
        // ---------------- phase 2: invalid descriptor -> status 1, channel stops
        begin
            automatic int m0 = msi_seen[0];
            automatic desc_t d = new_desc(0, 4096, 0);
            d.host += 64; d.expect_status = 1;
            submit(0, d);
            wait_done("invalid descriptor");
            expect_err(0, 1, "invalid descriptor");
            if (msi_seen[0] == m0) err("no MSI for an error entry without the interrupt flag");
            d = new_desc(0, 4096, 0); submit(0, d);
            wait_cycles(2000);
            if (sub[0].size() != 1) err("stopped channel processed a descriptor");
            check_stop(0, 1, 0, -1, "invalid descriptor");
            reset_channel(0);
            check_stop(0, 1, 0, -1, "invalid descriptor, after the reset");
            submit(0, new_desc(0, 8192, 1));
            wait_done("after reset");
        end

        // ---------------- phase 3: UR on an H2C data read -> status 2, tag freed (v1.5: a
        // final UR/CA is not quarantined, so IOMMU faults cannot starve the engine)
        base_quar = tags_quarantined;
        begin
            automatic desc_t d = new_desc(0, 16384, 0);
            d.expect_status = 2;
            bfm.ur_addr = d.host + 4096;
            submit(0, d);
            wait_done("UR");
            expect_err(0, 2, "UR");
            if (tags_quarantined != base_quar) err($sformatf("UR tag quarantined: %0d, expected %0d", tags_quarantined, base_quar));
            while (!engine_idle) @(posedge clk200);
            if (top.core.eng.cplh_out != 0 || top.core.eng.cpld_out != 0)
                err($sformatf("UR tag still holds its admission reservation: CplH %0d CplD %0d", top.core.eng.cplh_out, top.core.eng.cpld_out));
            reset_channel(0);
        end

        // ---------------- phase 4: timeout -> status 3, kill, late completions dropped
        begin logic [31:0] v; rd(R_EDGE_LO, v); base_late = int'(v[15:0]); end
        base_quar = tags_quarantined;
        begin
            automatic desc_t d = new_desc(0, 2048, 0);
            d.expect_status = 3;
            while (!engine_idle) @(posedge clk200);
            submit(0, d);
            // hold the data reads (the descriptor fetch is let through first)
            while (bfm.outstanding_reads() != 0 || top.core.eng.g_ch[0].ch.state != 4'd6) @(posedge clk250);
            bfm.hold_new_reads = 1;
            wait_done("timeout");
            bfm.hold_new_reads = 0;
            for (int t = 0; t < 32; t++) bfm.withhold_tag(8'(t), 0);
            wait_cycles(3000);
            expect_err(0, 3, "timeout");
            if (tags_quarantined == base_quar) err("timed-out tags were not quarantined");
            begin logic [31:0] v; rd(R_EDGE_LO, v);
                if (int'(v[15:0]) == base_late) err("late completions after timeout not counted by the edge"); end
            reset_channel(0);
            run_followup("after timeout");
        end

        // ---------------- phase 5: DDR read error on C2H -> status 4
        begin
            automatic desc_t d = new_desc(1, 8192, 0);
            d.expect_status = 4;
            bad_line_lo = (d.card + 4096) >> 6; bad_line_hi = bad_line_lo;
            submit(1, d);
            wait_done("DDR error");
            bad_line_lo = -1; bad_line_hi = -1;
            expect_err(1, 4, "DDR read error");
            reset_channel(1);
            submit(1, new_desc(1, 4096, 0));
            wait_done("after DDR error");
        end

        // ---------------- phase 5b: DDR write error on H2C -> status 4
        begin
            automatic desc_t d = new_desc(0, 8192, 0);
            d.expect_status = 4;
`ifdef GOBLINDMA_TB_REAL_DDR
            d.card = 64'h00FF_E000;   // page 4094 owned, page 4095 not: the lease is refused
`else
            bad_line_lo = (d.card + 2048) >> 6; bad_line_hi = bad_line_lo + 3;
`endif
            submit(0, d);
            wait_done("DDR write error");
            bad_line_lo = -1; bad_line_hi = -1;
            expect_err(0, 4, "DDR write error");
            reset_channel(0);
            submit(0, new_desc(0, 4096, 0));
            wait_done("after DDR write error");
        end

        // ---------------- phase 5c: errors with several H2C descriptors in flight
        // (Phase C overlap: the error goes to the descriptor it hit, in order;
        // the ones before it complete, the ones after it get no entry and are
        // at most partial in the stop record). Same CQ results without overlap.
        if (!$test$plusargs("no5c")) begin
            int a, lat0 = bfm.cpl_delay_base; bit ov0 = pf_mask[0];
            // a long host latency keeps the next descriptor issuing while the
            // error comes back, so the error lands across descriptors
            bfm.cpl_delay_base = 300;
            // a: UR in the second of three
            begin
                automatic desc_t da = new_desc(0, 16384, 0), db = new_desc(0, 16384, 0), dc = new_desc(0, 8192, 0);
                db.expect_status = 2;
                while (!engine_idle) @(posedge clk200);
                a = sq_tail_h[0];
                bfm.ur_addr = db.host + 16384 - 512;   // B's last read
                hold_db = 1; submit(0, da); submit(0, db); submit(0, dc); hold_db = 0; ring(0);
                wait_left(0, 1, "5c-a UR in the second");
                bfm.ur_addr = -1;
                expect_err(0, 2, "5c-a");
                check_stop_r(0, 2, 0, ov0 ? 1 : 0, (a + 2) % 16, "5c-a");
                reset_channel(0);
            end
            // b: DDR write error late in the first of three (model DDR: the
            // real chain's refused page sits next to the C2H region)
`ifndef GOBLINDMA_TB_REAL_DDR
            begin
                automatic desc_t da = new_desc(0, 16384, 0), db = new_desc(0, 16384, 0), dc = new_desc(0, 8192, 0);
                da.expect_status = 4;
                while (!engine_idle) @(posedge clk200);
                a = sq_tail_h[0];
                // A's last line: its acknowledgement comes after release moved to B
                bad_line_lo = (da.card + 16384 - 64) >> 6; bad_line_hi = bad_line_lo;
                hold_db = 1; submit(0, da); submit(0, db); submit(0, dc); hold_db = 0; ring(0);
                wait_left(0, 2, "5c-b DDR error in the first");
                bad_line_lo = -1; bad_line_hi = -1;
                expect_err(0, 4, "5c-b");
                check_stop_r(0, 4, 0, ov0 ? 2 : 0, (a + 1) % 16, "5c-b");
                reset_channel(0);
            end
`endif
            // c: UR late in the first of two
            begin
                automatic desc_t da = new_desc(0, 16384, 0), db = new_desc(0, 16384, 0);
                da.expect_status = 2;
                while (!engine_idle) @(posedge clk200);
                a = sq_tail_h[0];
                bfm.ur_addr = da.host + 16384 - 512;   // A's last read
                hold_db = 1; submit(0, da); submit(0, db); hold_db = 0; ring(0);
                wait_left(0, 1, "5c-c UR in the first");
                bfm.ur_addr = -1;
                expect_err(0, 2, "5c-c");
                check_stop_r(0, 2, 0, ov0 ? 1 : 0, (a + 1) % 16, "5c-c");
                reset_channel(0);
            end
            // d: an invalid descriptor after two good ones; nothing after it starts
            begin
                automatic desc_t da = new_desc(0, 4096, 1), db = new_desc(0, 4096, 0), dc = new_desc(0, 4096, 0), dd = new_desc(0, 4096, 0);
                dc.host += 64; dc.expect_status = 1;
                while (!engine_idle) @(posedge clk200);
                a = sq_tail_h[0];
                hold_db = 1; submit(0, da); submit(0, db); submit(0, dc); submit(0, dd); hold_db = 0; ring(0);
                wait_left(0, 1, "5c-d invalid third");
                expect_err(0, 1, "5c-d");
                check_stop_r(0, 1, 0, 0, (a + 3) % 16, "5c-d");
                reset_channel(0);
            end
            bfm.cpl_delay_base = lat0;
            submit(0, new_desc(0, 16384, 1)); submit(0, new_desc(0, 4096, 0));
            wait_done("after 5c");
            $display("overlap error phase ok");
        end

        // ---------------- phase 6: CQ full -> engine waits for CQ_HEAD (F14)
        begin
            automatic int cq_writes_before = 0, cq_writes_after = 0;
            consume_on = 0;
            for (int i = 0; i < 15; i++) submit(1, new_desc(1, 256, 0));
            wait_cycles(20000);
            // 16-entry CQ holds 15; the 15th waits for space only if a 16th is queued
            if (sub[1].size() != 15) err("submitted count");
            begin logic [31:0] v; rd(chr(1, 'h30), v);
                if (top.core.eng.g_ch[1].ch.state != 4'd0 || int'(v[15:0]) != (cq_head_h[1] + 15) % 16)
                    err($sformatf("CQ fill: tail %0d head %0d", v[15:0], cq_head_h[1])); end
            submit(1, new_desc(1, 256, 0));
            wait_cycles(5000);
            begin logic [31:0] v; rd(chr(1, 'h30), v);
                if (int'(v[15:0]) != (cq_head_h[1] + 15) % 16) err("engine wrote into a full CQ"); end
            consume_on = 1;
            wait_done("CQ full");
        end

        // ---------------- phase 7: quarantine exhausts admission -> status 5, engine reset
        begin
            automatic desc_t d = new_desc(0, 65536, 0);
            d.expect_status = 3;
            while (!engine_idle) @(posedge clk200);
            submit(0, d);
            while (bfm.outstanding_reads() != 0 || top.core.eng.g_ch[0].ch.state != 4'd6) @(posedge clk250);
            bfm.hold_new_reads = 1;
            wait_done("bulk timeout");
            bfm.hold_new_reads = 0;
            for (int t = 0; t < 32; t++) bfm.withhold_tag(8'(t), 0);
            wait_cycles(3000);
            reset_channel(0);
            if (!will_starve(READ_ROWS)) err($sformatf("bulk timeout left room: CplH %0d/%0d CplD %0d/%0d tags %0d",
                top.core.eng.cplh_out, top.core.cpl_spc_header, top.core.eng.cpld_out, top.core.cpl_spc_data, $countones(top.core.eng.alloc)));
            run_followup("starvation");
            if (starved_seen == 0) err("no starvation (status 5) observed");
        end

        // ---------------- phase 8: acknowledged channel resets in every state (v1.5, C2)
        // 8a: during the descriptor fetch (FWAIT or PF_WAIT), fetch held: no ack until it returns
        begin
            int g0, g;
            while (!engine_idle) @(posedge clk200);
            bfm.hold_new_reads = 1;
            submit(0, new_desc(0, 8192, 0));
            // the fetch is outstanding: FWAIT, or with prefetch the fetcher's PF_WAIT
            while (top.core.eng.g_ch[0].ch.state != 4'd2 && top.core.eng.g_ch[0].ch.pfs != 3'd2) @(posedge clk200);
            reset_request(0, g0);
            wait_cycles(1500);
            gen_read(0, g); if (g != g0) err("reset acknowledged with the descriptor fetch outstanding");
            bfm.hold_new_reads = 0;
            for (int t = 0; t < 32; t++) bfm.withhold_tag(8'(t), 0);
            reset_finish(0, g0, "reset in FWAIT");
            submit(0, new_desc(0, 8192, 1)); wait_done("after reset in FWAIT");
        end
        // 8b: during H2C data with reads held: drain before the ack, no CQ entry
        base_quar = tags_quarantined;
        begin
            int g0, g, idx;
            logic [31:0] v;
            while (!engine_idle) @(posedge clk200);
            idx = sq_tail_h[0];
            submit(0, new_desc(0, 65536, 0));
            while (bfm.outstanding_reads() != 0 || top.core.eng.g_ch[0].ch.state != 4'd6) @(posedge clk250);
            bfm.hold_new_reads = 1;
            wait_cycles(300);
            reset_request(0, g0);
            wait_cycles(1500);
            gen_read(0, g); if (g != g0) err("reset acknowledged with H2C reads outstanding");
            bfm.hold_new_reads = 0;
            for (int t = 0; t < 32; t++) bfm.withhold_tag(8'(t), 0);
            reset_finish(0, g0, "reset in H2C data");
            if (tags_quarantined != base_quar) err("reset in H2C data quarantined tags");
            // the descriptor had started: [retired, issued) is the partial one
            check_stop(0, 0, 1, idx, "reset in H2C data");
            // the record is kept until the channel is next enabled
            wr(R_CTRL, ctrl_word(enables & 2'b10, 2'b00, 1'b0)); wait_cycles(100);
            rd('h880, v); if (!v[0]) err("stop record cleared by disabling the channel");
            wr(R_CTRL, ctrl_word(enables, 2'b00, 1'b0)); wait_cycles(100);
            rd('h880, v); if (v[0]) err("stop record not cleared when the channel was enabled");
            submit(0, new_desc(0, 16384, 0)); submit(1, new_desc(1, 16384, 0));
            wait_done("after reset in H2C data");
        end
        // 8c: during C2H data
        begin
            while (!engine_idle) @(posedge clk200);
            submit(1, new_desc(1, 262144, 0));
            while (top.core.eng.g_ch[1].ch.state != 4'd6) @(posedge clk200);
            wait_cycles(500);
            reset_channel(1);
            submit(1, new_desc(1, 16384, 1)); wait_done("after reset in C2H data");
        end
        // 8f: a small C2H descriptor finishes into the edge FIFOs (rows and its CQ
        // entry) while TX is stalled; the channel is idle with nothing owned, so
        // only the posted-drain gate holds the ack back
        begin
            int g0;
            logic [3:0] gen_int;
            while (!engine_idle) @(posedge clk200);
            submit(1, new_desc(1, 4096, 0));
            while (top.core.eng.g_ch[1].ch.state != 4'd6) @(posedge clk200);
            bfm.tx_ready_low_pct = 100;
            wait_cycles(2000);
            if (top.core.eng.g_ch[1].ch.state != 4'd0) err("8f: channel not idle with its writes held in the edge");
            if (top.core.posted_sent == top.core.eng.p_acc) err("8f: nothing was held in the edge (test ineffective)");
            gen_int = top.core.eng.ch_reset_gen[7:4];
            g0 = int'(gen_int);   // TX is stalled: register reads cannot complete
            wr(R_CTRL, ctrl_word(enables, 2'b10, 1'b0));
            wait_cycles(4000);
            if (top.core.eng.ch_reset_gen[7:4] != gen_int) err("8f: reset acknowledged before the channel's posted writes left the edge");
            // PCIe ordering: a register read issued now must complete after the
            // held writes (a completion never passes a posted write)
            begin
                automatic logic [15:0] need = top.core.eng.p_acc, sent_at_cpl;
                fork
                    begin logic [31:0] v; rd(R_STATUS, v); sent_at_cpl = top.core.edge_i.tx.posted_sent; end
                    begin wait_cycles(500); bfm.tx_ready_low_pct = 20; end
                join
                if (sent_at_cpl != need)
                    err($sformatf("8f: register completion passed posted writes (%0d of %0d sent)", sent_at_cpl, need));
            end
            reset_finish(1, g0, "idle reset with writes held");
            submit(1, new_desc(1, 16384, 0)); wait_done("after idle reset with writes held");
        end
        // 8e: C2H writes queued in the edge behind a stalled TX: the ack must wait
        // until they are on tx_st, so no completion showing the new generation
        // can overtake them (PCIe: a completion never passes a posted write)
        begin
            int g0;
            logic [3:0] gen_int;
            while (!engine_idle) @(posedge clk200);
            submit(1, new_desc(1, 262144, 0));
            while (top.core.eng.g_ch[1].ch.state != 4'd6) @(posedge clk200);
            wait_cycles(400);
            gen_read(1, g0);
            bfm.tx_ready_low_pct = 100;
            wait_cycles(300);
            gen_int = top.core.eng.ch_reset_gen[7:4];
            wr(R_CTRL, ctrl_word(enables, 2'b10, 1'b0));   // inbound write: no TX needed
            wait_cycles(4000);
            if (top.core.eng.ch_reset_gen[7:4] != gen_int) err("reset acknowledged with posted writes held in the edge");
            if (top.core.posted_sent == top.core.eng.p_acc) err("8e: nothing was held in the edge (test ineffective)");
            bfm.tx_ready_low_pct = 20;
            reset_finish(1, g0, "reset with TX stalled");
            submit(1, new_desc(1, 16384, 0)); wait_done("after reset with TX stalled");
        end
        // 8g: C2H resets swept across the data phase with TX back-pressured, so
        // a posted offer is often pending when the stop lands (drain must wait
        // for its grant, never strand it)
        begin
            bfm.tx_ready_low_pct = 70;
            for (int k = 0; k < 48; k++) begin
                while (!engine_idle) @(posedge clk200);
                submit(1, new_desc(1, 16384, 0));
                while (top.core.eng.g_ch[1].ch.state != 4'd6) @(posedge clk200);
                wait_cycles(3 * k + ($urandom % 3));
                reset_channel(1);
            end
            bfm.tx_ready_low_pct = 20;
            submit(1, new_desc(1, 16384, 0)); wait_done("after reset sweep");
        end
        // 8h: one channel reset while the other runs under load (the card's
        // reset trial: both rings full of 4 KiB descriptors). The channel not
        // reset must complete every descriptor.
        begin
            for (int k = 0; k < 24; k++) begin
                automatic int rch = k % 2, other = 1 - rch, g0, n_before;
                while (!engine_idle) @(posedge clk200);
                for (int i = 0; i < 12; i++) begin submit(0, new_desc(0, 4096, 0)); submit(1, new_desc(1, 4096, 0)); end
                wait_cycles(40 + 37 * k);
                reset_request(rch, g0);
                n_before = sub[other].size();
                reset_finish(rch, g0, $sformatf("8h round %0d reset ch%0d", k, rch));
                begin int t = 0;
                    while (sub[other].size() != 0 && t < 200000) begin @(posedge clk200); t++; end
                    if (sub[other].size() != 0)
                        err($sformatf("8h round %0d: ch%0d stalled with %0d of %0d outstanding after a ch%0d reset (state %0d)",
                                      k, other, sub[other].size(), n_before, rch,
                                      other ? top.core.eng.g_ch[1].ch.state : top.core.eng.g_ch[0].ch.state));
                end
                if (errors != 0) break;
            end
        end
        // 8i: reset while a C2H line read is offered and not yet taken (DDR
        // back-pressure, nothing else outstanding). The drain must wait for the
        // offer to be taken and answered; found on the card (2026-11-15 reset
        // trial, rounds 21 and 51: ch1 DDR watchdog after a reset).
        for (int v = 0; v < 2; v++) begin
            automatic int g0, t = 0;
            while (!engine_idle) @(posedge clk200);
            ddr_hold = 1;
            submit(1, new_desc(1, 4096, 0));
            while (!(top.core.eng.g_ch[1].ch.state == 4'd6 && top.core.eng.g_ch[1].ch.ln_valid) && t < 20000) begin
                @(posedge clk200); t++;
            end
            if (t >= 20000) err("8i: ch1 never offered a DDR line");
            if (v == 0) begin
                reset_request(1, g0);
                wait_cycles(400);
                ddr_hold = 0;
                reset_finish(1, g0, "8i channel reset with a line offered");
            end else begin
                fork begin wait_cycles(400); ddr_hold = 0; end join_none
                engine_reset();
                program_rings();
            end
            ddr_hold = 0;
            wait_cycles(500);
            for (int i = 0; i < 4; i++) submit(1, new_desc(1, 4096, 0));
            wait_done($sformatf("8i after a %s reset with a line offered", v ? "engine" : "channel"));
            if (errors != 0) break;
        end
        // 8j: the card's reset trial (goblindma-tool --reset-trial): both rings
        // loaded with 4 KiB descriptors (a new DDR page per descriptor in each
        // direction), then channel 0, channel 1 or the engine reset in turn
        // at a sweeping delay. Every descriptor left must complete and the
        // next round must run. On the card the drain defect showed here: an
        // engine reset left an uncounted C2H read and the next round hung.
        for (int k = 0; k < 60; k++) begin
            automatic int which = k % 3, g0, t = 0;
            while (!engine_idle && t < 200000) begin @(posedge clk200); t++; end
            if (!engine_idle) begin err($sformatf("8j round %0d: engine not idle before the round", k)); break; end
            for (int i = 0; i < 12; i++) begin submit(0, new_desc(0, 4096, 0)); submit(1, new_desc(1, 4096, 0)); end
            wait_cycles(20 + 53 * (k % 41) + $urandom % 16);
            if (which == 2) engine_reset();
            else begin
                reset_request(which, g0);
                reset_finish(which, g0, $sformatf("8j round %0d reset ch%0d", k, which));
            end
            t = 0;
            while ((sub[0].size() != 0 || sub[1].size() != 0) && t < 200000) begin @(posedge clk200); t++; end
            if (sub[0].size() != 0 || sub[1].size() != 0)
                err($sformatf("8j round %0d (%s reset): outstanding h2c %0d c2h %0d, states %0d/%0d, faults %h/%h",
                              k, which == 2 ? "engine" : (which ? "ch1" : "ch0"), sub[0].size(), sub[1].size(),
                              top.core.eng.g_ch[0].ch.state, top.core.eng.g_ch[1].ch.state,
                              top.core.eng.ch_fault[24:0], top.core.eng.ch_fault[49:25]));
            if (errors != 0) break;
        end
        // 8d: idle with a full CQ (the channel waits for CQ space)
        begin
            consume_on = 0;
            for (int i = 0; i < 15; i++) submit(1, new_desc(1, 256, 0));
            wait_cycles(20000);
            reset_channel(1);
            consume_on = 1;
            submit(1, new_desc(1, 4096, 0)); wait_done("after reset with the CQ full");
        end
        $display("reset phase ok");

        // ---------------- phase 9: engine reset under load on both channels
        begin
            for (int i = 0; i < 6; i++) begin submit(0, new_desc(0, 32768, 0)); submit(1, new_desc(1, 32768, 0)); end
            wait_cycles(3000);
            engine_reset();
            submit(0, new_desc(0, 8192, 0)); submit(1, new_desc(1, 8192, 0));
            wait_done("after engine reset under load");
        end

        // ---------------- phase 10: timed-out tags stay quarantined across an engine
        // reset; their late completions are dropped and the tags are not reissued
        begin
            automatic desc_t d = new_desc(0, 4096, 0);
            int q, late0;
            logic [31:0] v;
            d.expect_status = 3;
            rd(R_EDGE_LO, v); late0 = int'(v[15:0]);
            while (!engine_idle) @(posedge clk200);
            submit(0, d);
            while (bfm.outstanding_reads() != 0 || top.core.eng.g_ch[0].ch.state != 4'd6) @(posedge clk250);
            bfm.hold_new_reads = 1;
            wait_done("timeout before engine reset");
            bfm.hold_new_reads = 0;          // later reads complete; the timed-out ones stay withheld
            expect_err(0, 3, "timeout before engine reset");
            q = tags_quarantined;
            if (q == 0) err("no tag quarantined by the timeout");
            engine_reset();
            if (tags_quarantined != q) err($sformatf("engine reset changed the quarantine %0d -> %0d", q, tags_quarantined));
            // traffic while the quarantined reads are still pending at the host:
            // the model fails on a reissued tag
            if (!will_starve(READ_ROWS)) begin
                submit(0, new_desc(0, 16384, 0)); submit(1, new_desc(1, 8192, 0));
                wait_done("traffic with quarantined tags pending");
            end
            for (int t = 0; t < 32; t++) bfm.withhold_tag(8'(t), 0);
            wait_cycles(3000);
            rd(R_EDGE_LO, v);
            if (int'(v[15:0]) == late0) err("late completions after engine reset not counted");
            if (tags_quarantined != q) err("late completions released quarantined tags");
            link_reset("quarantine clear");
            submit(0, new_desc(0, 8192, 0)); submit(1, new_desc(1, 8192, 0));
            wait_done("after link reset");
        end
        $display("engine reset phase ok");

        // ---------------- phase 11: soft faults (config, doorbells) and recovery by reset
        begin
            // CQ_HEAD outside the ring
            set_reg_cq_head(1, 16'h20);
            wait_cycles(200);
            expect_fault(1, 3, 0, "CQ_HEAD out of range");
            reset_channel(1);
            // CQ_HEAD past CQ_TAIL (nothing completed)
            set_reg_cq_head(1, 5);
            wait_cycles(200);
            expect_fault(1, 3, 0, "CQ_HEAD past CQ_TAIL");
            reset_channel(1);
            // SQ_TAIL outside the ring
            set_reg_sq_tail(0, 16'h40);
            wait_cycles(200);
            expect_fault(0, 2, 0, "SQ_TAIL out of range");
            reset_channel(0);
            // MSI vector not below FEATURES[11:8], enabled at channel enable
            enables = 2'b01; wr(R_CTRL, ctrl_word(enables, 2'b00, 1'b0));
            wr(chr(1, 'h18), 32'h107);
            enables = 2'b11; wr(R_CTRL, ctrl_word(enables, 2'b00, 1'b0));
            wait_cycles(200);
            expect_fault(1, 1, 0, "MSI vector 7");
            enables = 2'b01; wr(R_CTRL, ctrl_word(enables, 2'b00, 1'b0));
            reset_channel(1);
            wr(chr(1, 'h18), 32'h101);
            enables = 2'b11; wr(R_CTRL, ctrl_word(enables, 2'b00, 1'b0));
            expect_fault(1, 0, 0, "after reconfiguration");
            submit(0, new_desc(0, 8192, 1)); submit(1, new_desc(1, 8192, 1));
            wait_done("after soft faults");
        end
        $display("soft fault phase ok");

        // ---------------- phase 12: card range past 4 GiB -> status 1
        begin
            automatic desc_t d = new_desc(0, 8192, 0);
            d.card = 64'hffff_f000; d.expect_status = 1;
            submit(0, d);
            wait_done("card range wrap");
            expect_err(0, 1, "card range wrap");
            reset_channel(0);
        end

        // ---------------- phase 13: hard faults; reset is refused, a link reset recovers
        // 13a: DDR write acknowledgements lost -> DDR watchdog (code 4)
        begin
            int g0, g;
            ddr_drop_acks = 1;
            submit(0, new_desc(0, 8192, 0));
            begin int t = 0;
                while (top.core.eng.g_ch[0].ch.f_code == 0 && t < 400000) begin @(posedge clk200); t++; end end
            expect_fault(0, 4, 1, "DDR watchdog");
            reset_request(0, g0);
            wait_cycles(3000);
            gen_read(0, g); if (g != g0) err("reset acknowledged after a hard fault");
            link_reset("DDR watchdog");
            submit(0, new_desc(0, 8192, 0)); submit(1, new_desc(1, 8192, 0));
            wait_done("after DDR watchdog");
        end
        // 13b: posted writes never accepted (TX stalled, BME on) -> posted watchdog (code 5)
        begin
            int g0, g;
            while (!engine_idle) @(posedge clk200);
            submit(1, new_desc(1, 65536, 0));
            while (top.core.eng.g_ch[1].ch.state != 4'd6) @(posedge clk200);
            bfm.tx_ready_low_pct = 100;
            begin int t = 0;
                while (top.core.eng.g_ch[1].ch.f_code == 0 && t < 2000000) begin @(posedge clk200); t++; end end
            bfm.tx_ready_low_pct = 20;     // register reads need TX again
            expect_fault(1, 5, 1, "posted watchdog");
            reset_request(1, g0);
            wait_cycles(3000);
            gen_read(1, g); if (g != g0) err("reset acknowledged after a posted watchdog");
            link_reset("posted watchdog");
            submit(0, new_desc(0, 8192, 0)); submit(1, new_desc(1, 8192, 0));
            wait_done("after posted watchdog");
        end
        $display("hard fault phase ok");
        begin logic [31:0] v; rd(R_DDR_LINES, v); if (v == 0) err("DDR_LINES counter is 0 after traffic"); end

        // ---------------- phase 14: Phase C sequencer input (C3)
        if (!$test$plusargs("no14")) begin
            logic [31:0] v, pol, rej0;
            int recs, refused, reason, ref0;
            bit taken;
            longint h0lo = 64'h12_0000_0000, h0hi = 64'h14_0000_0000, h1lo = 64'h9000_0000, h1hi = 64'h1_0000_0000;
            while (!engine_idle) @(posedge clk200);
            rd('h810, pol);
            // 14a: grants and POLICY are configuration
            rd('h81c, rej0);
            grant_set(0, 0, 1, 5, 'h1111, h0lo, h0hi, 0, 64'h4000_0000);   // channels enabled: dropped
            wr('h810, pol | 32'h3_0000);
            rd('h81c, v); if (v != rej0 + 9) err($sformatf("grant/POLICY writes while enabled: rejects +%0d, expected 9", v - rej0));
            rd('h900, v); if (v != 0) err($sformatf("grant written while enabled: %h", v));
            chans_off();
            wr('h810, pol | 32'h3_0000);                                     // no valid grant yet
            rd('h810, v); if (v != pol) err($sformatf("POLICY took sequencer bits without a grant: %h", v));
            grant_set(0, 0, 1, 5, 'h1111, h0lo, h0hi, 0, 64'h4000_0000);
            grant_set(0, 1, 1, 6, 'h2222, h0lo, h0lo + 64'h10_0000, 0, 64'h4000_0000);   // 1 MiB of host
            grant_set(0, 3, 0, 5, 'h1111, h0lo, h0hi, 0, 64'h4000_0000);                 // not valid
            grant_set(1, 0, 1, 7, 'h3333, h1lo, h1hi, 64'h0080_0000, 64'h4000_0000);
            rd('h81c, rej0);
            wr('h908, 32'h0000_0800);                                        // low bits set: dropped
            rd('h81c, v); if (v != rej0 + 1) err("grant host base with low bits taken");
            rd('h908, v); if (v != h0lo[31:0]) err($sformatf("GRANT(0,0) host base lo %h", v));
            rd('h90c, v); if (v != h0lo[63:32]) err($sformatf("GRANT(0,0) host base hi %h", v));
            rd('h91c, v); if (v != 32'h4_0000) err($sformatf("GRANT(0,0) card end page %h", v));
            rd('h980, v); if (v != 32'h0701) err($sformatf("GRANT(1,0) control %h", v));
            wr('h810, pol | 32'h3_0000);
            rd('h810, v); if (v != (pol | 32'h3_0000)) err($sformatf("POLICY sequencer bits not taken: %h", v));
            chans_on();
            $display("sequencer 14a ok: grants and policy");

            // 14b: host and sequencer descriptors together on both channels
            for (int k = 0; k < 16; k++) begin
                for (int ch = 0; ch < 2; ch++) begin
                    while (sub[ch].size() >= 12) @(posedge clk200);
                    submit(ch, new_desc(ch, 256 * (1 + $urandom % 64), $urandom % 3 == 0));
                end
                seq_put(0, seq_new(0, 256 * (1 + $urandom % 64), 5, 'h1111, 0));
                seq_put(1, seq_new(1, 256 * (1 + $urandom % 64), 7, 'h3333, 0));
            end
            wait_done("sequencer mixed");
            seq_settle(0, "sequencer mixed"); seq_settle(1, "sequencer mixed");
            if (errors != 0 || bfm.errors != 0) $fatal(1, "sequencer mixed phase failed: tb %0d model %0d", errors, bfm.errors);
            $display("sequencer 14b ok: mixed traffic, h2c %0d c2h %0d host entries", completed[0], completed[1]);

            // 14c: every refusal reason; the channel keeps working
            seq_status(0, recs, ref0, reason);
            begin
                automatic seq_t s;
                automatic int reasons [$];
                s = seq_new(0, 4096, 5, 'h1111, 3); s.exp = 7; seq_put(0, s); reasons.push_back(1);   // grant not valid
                s = seq_new(0, 4096, 6, 'h1111, 0); s.exp = 7; seq_put(0, s); reasons.push_back(2);   // context
                s = seq_new(0, 4096, 5, 'h1112, 0); s.exp = 7; seq_put(0, s); reasons.push_back(2);   // epoch
                s = seq_new(0, 4096, 5, 'h1111, 0); s.d.len = 4000; s.exp = 7; seq_put(0, s); reasons.push_back(3);  // format
                s = seq_new(0, 4096, 5, 'h1111, 0); s.d.card = 64'hffff_f000; s.d.len = 8192; s.exp = 7;
                seq_put(0, s); reasons.push_back(3);                                                // card past 4 GiB
                s = seq_new(0, 4096, 5, 'h1111, 0); s.d.host = h0hi; s.exp = 7; seq_put(0, s); reasons.push_back(4);  // host outside
                s = seq_new(0, 8192, 6, 'h2222, 1); s.d.host = h0lo + 64'h10_0000 - 4096; s.exp = 7;
                seq_put(0, s); reasons.push_back(4);                                                // host end past the grant
                s = seq_new(0, 4096, 6, 'h2222, 1); s.d.host = h0lo - 4096; s.exp = 7; seq_put(0, s); reasons.push_back(4);  // below base
                s = seq_new(0, 4096, 5, 'h1111, 0); s.d.card = 64'h4000_0000; s.exp = 7; seq_put(0, s); reasons.push_back(5);  // card at end
                s = seq_new(0, 8192, 5, 'h1111, 0); s.d.card = 64'h4000_0000 - 4096; s.exp = 7;
                seq_put(0, s); reasons.push_back(5);                                                // card end past the grant
                s = seq_new(0, 4096, 5, 'h1111, 0); s.d.host = 64'hffff_ffff_ffff_f000; s.d.len = 8192; s.exp = 7;
                seq_put(0, s); reasons.push_back(3);                                                // host wraps 2^64
                s = seq_new(0, 4096, 6, 'h2222, 1); s.d.host = h0lo; seq_put(0, s);                // inside grant 1: accepted
                seq_settle(0, "sequencer refusals");
                seq_status(0, recs, refused, reason);
                if (refused != ref0 + reasons.size()) err($sformatf("refused %0d, expected %0d", refused - ref0, reasons.size()));
                if (reason != 3) err($sformatf("last refusal reason %0d, expected 3", reason));
                // one at a time for the reason register
                foreach (reasons[i]) begin
                    automatic seq_t t = seq_new(0, 4096, 5, 'h1111, 0);
                    case (reasons[i])
                        1: t.grant = 3;
                        2: t.epoch = 'h1;
                        3: t.d.len = 100;
                        4: t.d.host = h0hi;
                        default: t.d.card = 64'h4000_0000;
                    endcase
                    t.exp = 7;
                    seq_put(0, t);
                    wait_cycles(20);
                    seq_status(0, recs, refused, reason);
                    if (reason != reasons[i]) err($sformatf("refusal reason %0d, expected %0d", reason, reasons[i]));
                end
                seq_settle(0, "sequencer refusal reasons");
                expect_err(0, 0, "sequencer refusals");
                submit(0, new_desc(0, 8192, 0));
                wait_done("after sequencer refusals");
            end
            $display("sequencer 14c ok: refusals");

            // 14d: sink backpressure stops the port only; space is reserved
            begin
                automatic int n = 0;
                sink_ready[0] = 0;
                for (int k = 0; k < 12; k++) begin
                    seq_offer(0, seq_new(0, 4096, 5, 'h1111, 0), 3000, taken);
                    if (taken) n++; else break;
                end
                if (n != 8) err($sformatf("port took %0d offers with the sink held, expected 8", n));
                for (int k = 0; k < 6; k++) submit(0, new_desc(0, 8192, 0));
                wait_done("host traffic with the sink held");
                sink_ready[0] = 1;
                seq_settle(0, "sink backpressure");
            end
            $display("sequencer 14d ok: sink backpressure");

            // 14e: reset with both producers busy and the sink held
            for (int rep = 0; rep < 3; rep++) begin
                automatic int g0;
                sink_ready[0] = 0;
                hold_db = 1;
                for (int k = 0; k < 6; k++) submit(0, new_desc(0, 65536, 0));
                ring(0);
                hold_db = 0;
                for (int k = 0; k < 8; k++) begin
                    automatic seq_t s = seq_new(0, 65536, 5, 'h1111, 0);
                    s.exp = -1;
                    seq_offer(0, s, 3000, taken);
                    if (!taken) break;
                end
                wait_cycles(200 + 400 * rep);
                reset_request(0, g0);
                reset_finish(0, g0, "reset with the sink held");
                sink_ready[0] = 1;
                seq_settle(0, "reset with both producers");
            end
            submit(0, new_desc(0, 8192, 0));
            seq_put(0, seq_new(0, 8192, 5, 'h1111, 0));
            wait_done("after sequencer reset"); seq_settle(0, "after sequencer reset");
            $display("sequencer 14e ok: reset with both producers");

            // 14f: an error in a sequencer descriptor stops the channel
            begin
                automatic seq_t s = seq_new(0, 16384, 5, 'h1111, 0);
                logic [31:0] tail0;
                rd(chr(0, 'h30), tail0);
                s.exp = 2;
                bfm.ur_addr = s.d.host + 4096;
                seq_put(0, s);
                seq_settle(0, "sequencer UR");
                expect_err(0, 2, "sequencer UR");
                rd(chr(0, 'h28), v); if (v[31:16] != 16'(s.d.cookie)) err($sformatf("sequencer UR: ERROR cookie %0d", v[31:16]));
                rd('h880, v); if (!v[0] || !v[19] || v[18:16] != 2) err($sformatf("sequencer UR: stop record %h", v));
                rd(chr(0, 'h30), v); if (v != tail0) err("sequencer UR: CQ_TAIL moved");
                seq_offer(0, seq_new(0, 4096, 5, 'h1111, 0), 1000, taken);
                if (taken) err("stopped channel took a sequencer offer");
                reset_channel(0);
                seq_settle(0, "after sequencer UR");
                rd('h880, v); if (!v[19]) err("stop record source bit lost in the reset");
                seq_put(0, seq_new(0, 8192, 5, 'h1111, 0)); submit(0, new_desc(0, 8192, 0));
                wait_done("after sequencer UR reset"); seq_settle(0, "after sequencer UR reset");
            end
            $display("sequencer 14f ok: error in a sequencer descriptor");

            // 14g: the BAR2 test producer (POLICY[20])
            begin
                automatic desc_t d = new_desc(1, 16384, 0);
                logic [31:0] go0;
                int r0, f0, rs;
                while (!engine_idle) @(posedge clk200);
                chans_off();
                wr('h810, pol | 32'h13_0000);
                chans_on();
                @(negedge clk200);
                if (seq_ready != 2'b00) err("external port ready while the test producer is selected");
                seq_status(1, r0, f0, rs);
                rd('ha24, go0);
                wr('ha00, d.host[31:0]); wr('ha04, d.host[63:32]); wr('ha08, d.card[31:0]); wr('ha0c, 32'(d.len));
                wr('ha10, {16'(d.cookie), 16'd0}); wr('ha14, 32'h0002_1007);       // source 2, channel 1, grant 0, context 7
                wr('ha18, 32'h3333); wr('ha1c, 32'h0bad_cafe); wr('ha20, 32'd4242);
                wr('ha24, 0);
                begin int t = 0; do begin seq_status(1, recs, refused, reason); t++; end while (recs == r0 && t < 2000); end
                if (recs != r0 + 1) err("test producer: no sink record");
                rd('ha64, v); if (v[2:0] != 0) err($sformatf("test producer: status %0d", v[2:0]));
                rd('ha68, v); if (v != 32'(d.len)) err($sformatf("test producer: bytes %0d", v));
                rd('ha6c, v); if (v != 32'h0002_0007) err($sformatf("test producer: source/context %h", v));
                rd('ha70, v); if (v != 32'h3333) err($sformatf("test producer: epoch %h", v));
                rd('ha74, v); if (v != 32'h0bad_cafe) err($sformatf("test producer: job %h", v));
                rd('ha78, v); if (v != 32'd4242) err($sformatf("test producer: sequence %0d", v));
                rd('ha24, v); if (v[15:8] != go0[15:8] + 1 || v[7:0] != go0[7:0] + 1) err($sformatf("test producer: GO %h", v));
                check_data(1, d);
                wr('ha18, 32'h3334); wr('ha24, 0);                                  // wrong epoch: refused
                begin int t = 0; do begin seq_status(1, recs, refused, reason); t++; end while (recs == r0 + 1 && t < 2000); end
                rd('ha64, v); if (v[2:0] != 7 || v[18:16] != 2) err($sformatf("test producer refusal: %h", v));
                if (refused != f0 + 1) err("test producer refusal not counted");
                if (sinkq[1].size() != 0) err("external sink saw test producer records");
                chans_off();
                wr('h810, pol);
                chans_on();
            end
            $display("sequencer 14g ok: BAR2 test producer");
            if (errors != 0 || bfm.errors != 0) $fatal(1, "sequencer phase failed: tb %0d model %0d", errors, bfm.errors);
            $display("sequencer phase ok");
        end

        // ---------------- phase 15: platform event MSI (2.5 step 6)
        if (!$test$plusargs("no15")) begin
            logic [31:0] v;
            int e0, d0, n;
            while (!engine_idle) @(posedge clk200);
            // off by default: a pending event raises nothing
            rd(R_EVT, v); if (v != 0) err($sformatf("15a EVENT_MSI before %h", v));
            ev_set(1'b1); wait_cycles(400);
            rd(R_EVT, v); if (v != 32'h0001_0000) err($sformatf("15a pending, disabled: EVENT_MSI %h", v));
            if (evt_seen[0] + evt_seen[1] != 0) err("15a event MSI while disabled");
            // malformed writes are dropped and counted
            rd(R_CTRL_CNT, v); d0 = int'(v[15:0]);
            wr(R_EVT, 32'h0000_0104);                 // enable, vector 4 (>= FEATURES[11:8])
            wr(R_EVT, 32'h0000_0202);                 // reserved bit
            rd(R_CTRL_CNT, v); if (int'(v[15:0]) != d0 + 2) err($sformatf("15b dropped %0d, expected %0d", v[15:0], d0 + 2));
            rd(R_EVT, v); if (v[8:0] != 0) err($sformatf("15b EVENT_MSI changed by a dropped write %h", v));
            if (evt_seen[0] + evt_seen[1] != 0) err("15b event MSI from a dropped write");
            // enabling with an event already pending interrupts once, at once
            wr(R_EVT, 32'h0000_0102); rd(R_EVT, v);   // posted: read back before relying on it
            ev_wait(0, 1, "15c enable with pending");
            wait_cycles(2000);
            if (evt_seen[0] != 1) err($sformatf("15c %0d MSIs for one held event", evt_seen[0]));
            rd(R_EVT, v); if (v != 32'h0101_0102) err($sformatf("15c EVENT_MSI %h", v));
            // drain (level falls), a new event: one more; the shortest gap (one 125 MHz cycle)
            ev_set(1'b0); ev_set(1'b1);
            ev_wait(0, 2, "15d next event after one-cycle gap");
            ev_set(1'b0); wait_cycles(100); ev_set(1'b1);
            ev_wait(0, 3, "15d next event");
            // vector 3
            ev_set(1'b0);
            wr(R_EVT, 32'h0000_0103); rd(R_EVT, v);   // posted: read back before relying on it
            ev_set(1'b1);
            ev_wait(1, 1, "15e vector 3");
            if (evt_seen[0] != 3) err("15e vector 2 count moved");
            // beside channel MSIs: an interrupting H2C descriptor and an event together
            ev_set(1'b0);
            begin
                automatic int m0 = msi_seen[0];
                automatic desc_t d = new_desc(0, 8192, 1);
                submit(0, d);
                ev_set(1'b1);
                wait_done("15f channel and event");
                ev_wait(1, 2, "15f event beside channel traffic");
                n = 0; while (msi_seen[0] == m0 && n < 20000) begin @(posedge clk200); n++; end
                if (msi_seen[0] == m0) err("15f no channel MSI beside the event");
            end
            // MSI disabled in config space: nothing, and nothing stale when it returns
            ev_set(1'b0);
            bfm.msi_enable = 1'b0; wait_cycles(400);
            e0 = evt_seen[1];
            ev_set(1'b1); wait_cycles(400); ev_set(1'b0);
            bfm.msi_enable = 1'b1; wait_cycles(1000);
            if (evt_seen[1] != e0) err("15g event MSI with MSI disabled, or stale after re-enable");
            // enable bit off: silence, and no requests counted
            wr(R_EVT, 32'h0000_0003); rd(R_EVT, v);   // posted: read back before relying on it
            rd(R_EVT, v); n = int'(v[31:24]);
            ev_set(1'b1); wait_cycles(400); ev_set(1'b0); wait_cycles(100); ev_set(1'b1); wait_cycles(400);
            rd(R_EVT, v);
            if (int'(v[31:24]) != n || v[8] || !v[16]) err($sformatf("15h disabled: EVENT_MSI %h (requests before %0d)", v, n));
            if (evt_seen[0] != 3 || evt_seen[1] != e0) err("15h event MSI with the enable bit off");
            ev_set(1'b0); wr(R_EVT, 32'h0);
            if (errors != 0 || bfm.errors != 0) $fatal(1, "event MSI phase failed: tb %0d model %0d", errors, bfm.errors);
            $display("event MSI phase ok: vector 2 %0d, vector 3 %0d", evt_seen[0], evt_seen[1]);
        end

        wait_cycles(2000);
        check_msi("end");
        if (!engine_idle) err("engine not idle at the end");
        begin logic [31:0] v; rd(R_STRAY, v); if (v != 0) err($sformatf("%0d stray events", v)); end
        if (bfm.errors != 0 || errors != 0) $fatal(1, "goblindma_engine failed: tb %0d model %0d", errors, bfm.errors);
        $display("GOBLINDMA_ENGINE_PASS mps=%0d rcb=%0d mrrs=%0d cplh=%0d cpld=%0d h2c_ddr_writes=%0d c2h_ddr_reads=%0d msi=%0d starved=%0d late=%0d ddr=%s",
                 MPS, RCB, MRRS, KO_CPLH, KO_CPLD, ddr_writes, ddr_reads, bfm.msi_count, starved_seen, top.edge_counters[15:0],
`ifdef GOBLINDMA_TB_REAL_DDR
                 $sformatf("real lookups=%0d refusals=%0d", lease_lookups, lease_refusals));
`else
                 "model");
`endif
        $finish;
    end
    initial begin
        #($test$plusargs("short") ? 20000000 : 200000000);
        $display("timeout state: ch0 state %0d fault %h sub %0d; ch1 state %0d fault %h sub %0d; quarantined %0d",
                 top.core.eng.g_ch[0].ch.state, top.core.eng.ch_fault[24:0], sub[0].size(),
                 top.core.eng.g_ch[1].ch.state, top.core.eng.ch_fault[49:25], sub[1].size(), tags_quarantined);
        $display("timeout edge: tx state %0d settle %0d cp_valid %b cp_sop %b cp_ok %b armed %b wait %0d taken %0d written %0d wh_valid %b wr_ok %b rd_ok %b bme %b",
                 top.core.edge_i.tx.state, top.core.edge_i.tx.settle, top.core.edge_i.tx.cp_valid, top.core.edge_i.tx.cp_sop,
                 top.core.edge_i.tx.cp_ok, top.core.edge_i.tx.cp_armed, top.core.edge_i.tx.cp_wait, top.core.edge_i.tx.wh_taken,
                 top.core.edge_i.tx.wh_written, top.core.edge_i.tx.wh_valid, top.core.edge_i.tx.wr_ok, top.core.edge_i.tx.rd_ok,
                 top.core.edge_i.tx.bme);
        $fatal(1, "timeout: tb errors %0d model errors %0d", errors, bfm.errors);
    end
endmodule

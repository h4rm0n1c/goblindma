// Shared real page authority, fault manager, fast path and EMIF model.
    // ---------------- memory service ----------------
    reg startup_qualified = 0;
    reg [1:0] client_allocate_valid = 0;
    wire [1:0] client_allocate_ready, client_allocation_valid;
    reg [1:0] client_allocation_ready = 0;
    wire client_allocation_success;
    wire [3:0] client_allocation_page;
    wire exhausted;
    reg api_retire_valid = 0;
    reg [3:0] api_retire_page = 0;
    wire service_retire_ready;
    wire runtime_retire_valid, runtime_retire_ready;
    wire [3:0] runtime_retire_page;
    wire service_retire_valid = api_retire_valid || runtime_retire_valid;
    wire [3:0] service_retire_page = runtime_retire_valid ? runtime_retire_page : api_retire_page;
    wire api_retire_ready = service_retire_ready && !runtime_retire_valid;
    assign runtime_retire_ready = service_retire_ready;
    wire retirement_notice_valid;
    wire [3:0] retirement_notice_page;
    wire retire_done_valid;
    wire [3:0] retire_done_page;
    wire [1:0] client_request_ready, client_response_valid;
    wire [1023:0] client_response_readdata;
    wire [7:0] client_response_error;
    wire service_fault_valid, service_fault_ready;
    wire [3:0] service_fault_page;
    wire svc_read, svc_write, svc_waitrequest, svc_readdatavalid;
    wire [9:0] svc_address;
    wire [511:0] svc_writedata, svc_readdata;
    wire [63:0] svc_byteenable;
    wire [3:0] svc_readdata_error;
    wire map_ready;
    wire [4:0] bad_page_count, usable_page_count, allocated_page_limit;
    wire map_probe_ready, map_probe_response_valid, map_probe_bad;
    wire retirement_barrier_active;
    wire line_drained, line_fast_fault_pending;
    wire admission_valid, admission_ready, admission_response_valid, admission_response_ok;
    wire [19:0] admission_page;
    wire [3:0] admission_response_page;
    wire [15:0] admission_id, admission_response_id;
    wire [31:0] admission_response_generation_gray, admission_generation_gray;

    ddr_multi_client_memory_service #(
        .PAGE_COUNT(16), .PAGE_ADDR_WIDTH(4), .COUNT_WIDTH(5),
        .WORD_ADDR_WIDTH(10), .CLIENT_COUNT(2)
    ) service (
        .clk(aclk), .reset_n(reset_n), .startup_qualified(startup_qualified),
        .client_allocate_valid(client_allocate_valid), .client_allocate_ready(client_allocate_ready),
        .client_allocation_valid(client_allocation_valid),
        .client_allocation_ready(client_allocation_ready),
        .client_allocation_success(client_allocation_success),
        .client_allocation_page(client_allocation_page), .exhausted(exhausted),
        .retire_valid(service_retire_valid), .retire_ready(service_retire_ready),
        .retire_page(service_retire_page),
        .retirement_notice_valid(retirement_notice_valid), .retirement_notice_ready(1'b1),
        .retirement_notice_page(retirement_notice_page),
        .retire_done_valid(retire_done_valid), .retire_done_page(retire_done_page),
        .client_request_valid(2'b00), .client_request_ready(client_request_ready),
        .client_request_write(2'b00), .client_request_page(8'd0),
        .client_request_word_in_page(12'd0), .client_request_writedata(1024'd0),
        .client_request_byteenable({128{1'b1}}),
        .client_response_valid(client_response_valid), .client_response_ready(2'b11),
        .client_response_readdata(client_response_readdata),
        .client_response_error(client_response_error),
        .runtime_fault_valid(service_fault_valid), .runtime_fault_ready(service_fault_ready),
        .runtime_fault_page(service_fault_page),
        .memory_read(svc_read), .memory_write(svc_write), .memory_address(svc_address),
        .memory_writedata(svc_writedata), .memory_byteenable(svc_byteenable),
        .memory_waitrequest(svc_waitrequest), .memory_readdatavalid(svc_readdatavalid),
        .memory_readdata(svc_readdata), .memory_readdata_error(svc_readdata_error),
        .map_ready(map_ready), .bad_page_count(bad_page_count),
        .usable_page_count(usable_page_count), .allocated_page_limit(allocated_page_limit),
        .map_probe_valid(1'b0), .map_probe_ready(map_probe_ready), .map_probe_page(4'd0),
        .map_probe_response_valid(map_probe_response_valid), .map_probe_bad(map_probe_bad),
        .retirement_barrier_active(retirement_barrier_active),
        .external_drained(line_drained), .external_hold(line_fast_fault_pending),
        .admission_valid(admission_valid), .admission_ready(admission_ready),
        .admission_page(admission_page[3:0]), .admission_id(admission_id),
        .admission_response_valid(admission_response_valid),
        .admission_response_page(admission_response_page),
        .admission_response_id(admission_response_id),
        .admission_response_ok(admission_response_ok),
        .admission_response_generation_gray(admission_response_generation_gray),
        .admission_generation_gray(admission_generation_gray));

    wire runtime_fault_valid, runtime_fault_ready;
    wire [19:0] runtime_fault_page;
    wire runtime_retired_valid;
    wire [3:0] runtime_retired_page;
    wire runtime_fault_busy, runtime_fault_failed;
    ddr_runtime_fault_manager #(.PAGE_ADDR_WIDTH(4), .TIMEOUT_CYCLES(2000)) fault_manager (
        .clk(aclk), .reset_n(reset_n),
        .fault_valid(runtime_fault_valid), .fault_ready(runtime_fault_ready),
        .fault_page(runtime_fault_page[3:0]),
        .retire_valid(runtime_retire_valid), .retire_ready(runtime_retire_ready),
        .retire_page(runtime_retire_page),
        .retire_done_valid(retire_done_valid), .retire_done_page(retire_done_page),
        .retired_valid(runtime_retired_valid), .retired_ready(1'b1),
        .retired_page(runtime_retired_page),
        .busy(runtime_fault_busy), .failed(runtime_fault_failed));

    // ---------------- fast path ----------------
    wire         mem_read, mem_write;
    wire [25:0]  mem_address;
    wire [511:0] mem_writedata;
    wire [63:0]  mem_byteenable;
    reg          mem_waitrequest = 0, mem_readdatavalid = 0;
    reg  [511:0] mem_readdata = 0;
    reg  [3:0]   mem_readdata_error = 0;
    ddr_line_fast_path #(.PAGE_COUNT(16), .PAGE_ADDR_WIDTH(20), .TRACK_DEPTH_LOG2(9)) fast (
        .clk(aclk), .reset_n(reset_n),
        .startup_qualified(startup_qualified), .map_ready(map_ready),
        .retirement_barrier_active(retirement_barrier_active),
        .allocated_page_limit({16'd0, allocated_page_limit}),
        .generation_gray(admission_generation_gray),
        .req_valid(d_valid), .req_ready(d_ready), .req_write(d_write),
        .req_lease_ok(d_lease_ok), .req_generation_gray(d_gen), .req_page(d_page),
        .req_line(d_line), .req_writedata(d_writedata), .req_byteenable(d_byteenable),
        .resp_valid(dr_valid), .resp_ready(dr_ready), .resp_readdata(dr_readdata),
        .resp_error(dr_error),
        .write_complete(d_wc), .write_error(d_we), .write_error_code(d_wcode),
        .svc_read(svc_read), .svc_write(svc_write), .svc_address({16'd0, svc_address}),
        .svc_writedata(svc_writedata), .svc_byteenable(svc_byteenable),
        .svc_waitrequest(svc_waitrequest), .svc_readdatavalid(svc_readdatavalid),
        .svc_readdata(svc_readdata), .svc_readdata_error(svc_readdata_error),
        .mem_read(mem_read), .mem_write(mem_write), .mem_address(mem_address),
        .mem_writedata(mem_writedata), .mem_byteenable(mem_byteenable),
        .mem_waitrequest(mem_waitrequest), .mem_readdatavalid(mem_readdatavalid),
        .mem_readdata(mem_readdata), .mem_readdata_error(mem_readdata_error),
        .svc_fault_valid(service_fault_valid), .svc_fault_ready(service_fault_ready),
        .svc_fault_page({16'd0, service_fault_page}),
        .fault_valid(runtime_fault_valid), .fault_ready(runtime_fault_ready),
        .fault_page(runtime_fault_page),
        .fast_fault_pending(line_fast_fault_pending), .drained(line_drained));

    // ---------------- EMIF model ----------------
    reg [511:0] ddr [0:1023];
    integer wait_percent = 15, lat_min = 6, lat_max = 30;
    reg hold_emif = 0, inject_ecc = 0;
    reg [25:0] ecc_addr = 0;
    integer q_due [$];
    reg [3:0] q_error [$];
    reg [511:0] q_data [$];
    integer acycle = 0, last_due = 0, due, i;
    integer emif_page_access [0:15];
    reg [15:0] retired_pages = 0;
    always @(posedge aclk) begin
        acycle = acycle + 1;
        if (reset_n && (mem_read || mem_write) && !mem_waitrequest) begin
            if (mem_address[25:6] >= 20'd16) fail("EMIF access outside the device");
            if (retired_pages[mem_address[9:6]])
                fail($sformatf("fast-path access to retired page %0d", mem_address[9:6]));
            emif_page_access[mem_address[9:6]] = emif_page_access[mem_address[9:6]] + 1;
            if (mem_write) begin
                for (i = 0; i < 64; i = i + 1)
                    if (mem_byteenable[i]) ddr[mem_address[9:0]][8*i +: 8] = mem_writedata[8*i +: 8];
            end else begin
                due = acycle + lat_min + ($urandom % (lat_max - lat_min + 1));
                if (due <= last_due) due = last_due + 1;
                last_due = due;
                q_due.push_back(due);
                q_data.push_back(ddr[mem_address[9:0]]);
                q_error.push_back(inject_ecc && mem_address == ecc_addr ? 4'hf : 4'd0);
            end
        end
        mem_readdatavalid <= 1'b0;
        if (q_due.size() != 0 && q_due[0] <= acycle) begin
            mem_readdatavalid <= 1'b1;
            mem_readdata <= q_data[0];
            mem_readdata_error <= q_error[0];
            void'(q_due.pop_front()); void'(q_data.pop_front()); void'(q_error.pop_front());
        end
        mem_waitrequest <= hold_emif || ($urandom % 100) < wait_percent;
    end
    always @(posedge aclk)
        if (!reset_n) retired_pages <= 0;
        else if (retire_done_valid) retired_pages[retire_done_page] <= 1'b1;

    task automatic allocate(input integer client, input [3:0] expected_page);
        begin
            @(negedge aclk); client_allocate_valid = 2'b01 << client;
            #0.1; while (!client_allocate_ready[client]) begin @(negedge aclk); end
            @(posedge aclk); #0.1;
            @(negedge aclk); client_allocate_valid = 0;
            while (!client_allocation_valid[client]) @(negedge aclk);
            if (!client_allocation_success || client_allocation_page !== expected_page)
                fail($sformatf("allocation got page %0d expected %0d", client_allocation_page, expected_page));
            client_allocation_ready[client] = 1;
            @(posedge aclk); #0.1;
            @(negedge aclk); client_allocation_ready[client] = 0;
        end
    endtask


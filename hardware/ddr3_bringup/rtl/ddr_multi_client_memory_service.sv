`timescale 1ns/1ps
`default_nettype none

// Multi-client wrapper around the shared health-managed memory path. It
// exposes the allocator/map once, arbitrates application requests fairly, and
// derives all_clients_drained from the mux's accepted request/response state.
// The serialized mux is a correctness prototype, not a throughput-optimized
// DMA fabric.
module ddr_multi_client_memory_service #(
    parameter integer PAGE_COUNT = 16,
    parameter integer PAGE_ADDR_WIDTH = $clog2(PAGE_COUNT),
    parameter integer COUNT_WIDTH = $clog2(PAGE_COUNT + 1),
    parameter integer WORD_ADDR_WIDTH = PAGE_ADDR_WIDTH + 6,
    parameter integer CLIENT_COUNT = 2
) (
    input  wire                                    clk,
    input  wire                                    reset_n,
    input  wire                                    startup_qualified,

    input  wire [CLIENT_COUNT-1:0]                 client_allocate_valid,
    output wire [CLIENT_COUNT-1:0]                 client_allocate_ready,
    output wire [CLIENT_COUNT-1:0]                 client_allocation_valid,
    input  wire [CLIENT_COUNT-1:0]                 client_allocation_ready,
    output wire                                    client_allocation_success,
    output wire [PAGE_ADDR_WIDTH-1:0]              client_allocation_page,
    output wire                                    exhausted,

    input  wire                                    retire_valid,
    output wire                                    retire_ready,
    input  wire [PAGE_ADDR_WIDTH-1:0]              retire_page,
    output wire                                    retirement_notice_valid,
    input  wire                                    retirement_notice_ready,
    output wire [PAGE_ADDR_WIDTH-1:0]              retirement_notice_page,
    output wire                                    retire_done_valid,
    output wire [PAGE_ADDR_WIDTH-1:0]              retire_done_page,

    input  wire [CLIENT_COUNT-1:0]                 client_request_valid,
    output wire [CLIENT_COUNT-1:0]                 client_request_ready,
    input  wire [CLIENT_COUNT-1:0]                 client_request_write,
    input  wire [CLIENT_COUNT*PAGE_ADDR_WIDTH-1:0] client_request_page,
    input  wire [CLIENT_COUNT*6-1:0]               client_request_word_in_page,
    input  wire [CLIENT_COUNT*512-1:0]             client_request_writedata,
    input  wire [CLIENT_COUNT*64-1:0]              client_request_byteenable,
    output wire [CLIENT_COUNT-1:0]                 client_response_valid,
    input  wire [CLIENT_COUNT-1:0]                 client_response_ready,
    output wire [CLIENT_COUNT*512-1:0]             client_response_readdata,
    output wire [CLIENT_COUNT*4-1:0]               client_response_error,

    output wire                                    runtime_fault_valid,
    input  wire                                    runtime_fault_ready,
    output wire [PAGE_ADDR_WIDTH-1:0]              runtime_fault_page,

    output wire                                    memory_read,
    output wire                                    memory_write,
    output wire [WORD_ADDR_WIDTH-1:0]              memory_address,
    output wire [511:0]                            memory_writedata,
    output wire [63:0]                             memory_byteenable,
    input  wire                                    memory_waitrequest,
    input  wire                                    memory_readdatavalid,
    input  wire [511:0]                            memory_readdata,
    input  wire [3:0]                              memory_readdata_error,

    output wire                                    map_ready,
    output wire [COUNT_WIDTH-1:0]                  bad_page_count,
    output wire [COUNT_WIDTH-1:0]                  usable_page_count,
    output wire [PAGE_ADDR_WIDTH:0]                allocated_page_limit,
    input  wire                                    map_probe_valid,
    output wire                                    map_probe_ready,
    input  wire [PAGE_ADDR_WIDTH-1:0]              map_probe_page,
    output wire                                    map_probe_response_valid,
    output wire                                    map_probe_bad,
    output wire                                    retirement_barrier_active
`ifdef CATAPULT_DDR_LINE_FABRIC
    // ddr_line_fast_path: its outstanding EMIF reads join the retirement
    // drain condition, and its pending runtime fault holds guarded requests.
    ,input wire                                    external_drained
    ,input wire                                    external_hold
`endif
`ifdef CATAPULT_PAGE_ADMISSION
    ,input wire                                    admission_valid
    ,output wire                                   admission_ready
    ,input wire [PAGE_ADDR_WIDTH-1:0]               admission_page
    ,input wire [15:0]                             admission_id
    ,output reg                                    admission_response_valid
    ,output reg [PAGE_ADDR_WIDTH-1:0]               admission_response_page
    ,output reg [15:0]                             admission_response_id
    ,output reg                                    admission_response_ok
    ,output reg [31:0]                             admission_response_generation_gray
    ,output reg  [31:0]                            admission_generation_gray
`endif
);
    wire [PAGE_ADDR_WIDTH-1:0] service_request_page;
    wire [CLIENT_INDEX_WIDTH-1:0] service_request_client;
    wire [5:0] service_request_word_in_page;
    wire [511:0] service_request_writedata;
    wire [63:0] service_request_byteenable;
    wire service_request_valid;
    wire service_request_ready;
    wire service_request_write;
    wire service_response_valid;
    wire service_response_ready;
    wire [511:0] service_response_readdata;
    wire [3:0] service_response_error;
    wire memory_service_request_valid;
    wire memory_service_request_ready;
    wire memory_service_request_write;
    wire [PAGE_ADDR_WIDTH-1:0] memory_service_request_page;
    wire [5:0] memory_service_request_word_in_page;
    wire [511:0] memory_service_request_writedata;
    wire [63:0] memory_service_request_byteenable;
    wire memory_service_response_valid;
    wire memory_service_response_ready;
    wire [511:0] memory_service_response_readdata;
    wire [3:0] memory_service_response_error;
    wire all_clients_drained;
    localparam integer CLIENT_INDEX_WIDTH =
        CLIENT_COUNT > 1 ? $clog2(CLIENT_COUNT) : 1;
    localparam [PAGE_ADDR_WIDTH:0] PAGE_COUNT_EXT =
        (PAGE_ADDR_WIDTH + 1)'(PAGE_COUNT);
    reg allocation_owner_valid;
    reg [CLIENT_INDEX_WIDTH-1:0] allocation_owner;
    reg [CLIENT_INDEX_WIDTH-1:0] allocation_rr;
    reg allocation_select_valid;
    reg [CLIENT_INDEX_WIDTH-1:0] allocation_select;
    integer allocation_scan;
    integer allocation_scan_index;
    wire allocator_allocate_valid;
    wire allocator_allocate_ready;
    wire allocator_allocation_valid;
    wire allocator_allocation_ready;
    wire allocator_allocation_success;
    wire [PAGE_ADDR_WIDTH-1:0] allocator_allocation_page;

    // The allocation frontier proves that every page below it has had one
    // successful grant. Record that grant's client in a small synchronous
    // RAM; pages at/above the frontier are rejected before the RAM result is
    // used, so the memory needs no reset-time clear or valid bit.
    reg [CLIENT_INDEX_WIDTH-1:0] page_owner [0:PAGE_COUNT-1];
    // Owner writes land one cycle after the allocation handshake: the
    // handshake decode (replay completion, allocator, client select) fans into
    // every page_owner M20K write enable and missed 200 MHz on its own
    // (2026-11-14 split seed 2, -0.074 ns). Reads that hit the pending write
    // take its data instead of the RAM (bypass_* below).
    reg owner_write_pending;
    // page_owner is 1M x 1 per copy (64 M20Ks each, two copies); one register
    // driving every block's address spread over the die and failed as a pure
    // route (PR base fits y7tGvK -0.413 ns, l2TIoX -0.046 ns, 0 logic levels).
    // MAX_FANOUT lets synthesis copy it so each copy sits near its blocks.
    // Even copied, one hop failed once the blocks spread over 40 M20K
    // columns (PR base fit LREdjl, X47..X87, 4.9 ns of wire, -0.302 ns), so
    // the write goes through a second stage (owner_store_*): stage 1 takes
    // the allocation, stage 2 holds the copied address next to the blocks.
    // Reads that hit either pending write take its data (bypass_* below).
    // A page is granted once, so the two stages never hold the same page.
    reg [PAGE_ADDR_WIDTH-1:0] owner_write_page;
    reg [CLIENT_INDEX_WIDTH-1:0] owner_write_data;
    reg owner_store_pending;
    (* altera_attribute = "-name MAX_FANOUT 16" *) reg [PAGE_ADDR_WIDTH-1:0] owner_store_page;
    reg [CLIENT_INDEX_WIDTH-1:0] owner_store_data;
    reg [CLIENT_INDEX_WIDTH-1:0] page_owner_ram_data, admission_owner_ram_data;
    reg service_bypass_hit, admission_bypass_hit;
    reg [CLIENT_INDEX_WIDTH-1:0] service_bypass_data, admission_bypass_data;
    wire [CLIENT_INDEX_WIDTH-1:0] page_owner_read_data =
        service_bypass_hit ? service_bypass_data : page_owner_ram_data;
    reg [2:0] ownership_state;
    localparam [2:0] OWNERSHIP_IDLE = 3'd0;
    localparam [2:0] OWNERSHIP_LOOKUP = 3'd1;
    localparam [2:0] OWNERSHIP_ISSUE = 3'd2;
    localparam [2:0] OWNERSHIP_WAIT = 3'd3;
    localparam [2:0] OWNERSHIP_REJECT = 3'd4;
    reg [CLIENT_INDEX_WIDTH-1:0] saved_request_client;
    reg [PAGE_ADDR_WIDTH-1:0] saved_request_page;
    reg [PAGE_ADDR_WIDTH:0] saved_allocation_frontier;
    reg saved_request_write;
    reg [5:0] saved_request_word_in_page;
    reg [511:0] saved_request_writedata;
    reg [63:0] saved_request_byteenable;
    reg [3:0] ownership_reject_error;

`ifdef CATAPULT_PAGE_ADMISSION
    reg [31:0] admission_generation;
    reg previous_barrier, previous_map_ready, probe_turn;
    reg [2:0] admission_state;
    reg [PAGE_ADDR_WIDTH-1:0] admission_page_q;
    reg [15:0] admission_id_q;
    reg [31:0] admission_start_generation;
    reg [CLIENT_INDEX_WIDTH-1:0] admission_owner_data;
    reg admission_reject_q;
    wire owner_probe_slot = admission_state == 0 && admission_valid &&
        startup_qualified && map_ready && !retirement_barrier_active &&
        !runtime_fault_valid && ownership_state == OWNERSHIP_IDLE &&
        probe_turn;
    assign admission_ready = owner_probe_slot;
    // Gray code of the current generation. The PCIe side samples
    // admission_generation_gray asynchronously, so drive it from a register:
    // a combinational XOR of a changing binary counter can glitch through
    // values that differ in more than one bit.
    wire [31:0] admission_generation_gray_now = admission_generation ^ (admission_generation >> 1);
    always @(posedge clk) admission_generation_gray <= reset_n ? admission_generation_gray_now : 32'd0;
    wire service_map_probe_ready, service_map_probe_response_valid, service_map_probe_bad;
    reg health_probe_inflight, health_probe_admission, health_probe_turn;
    wire health_probe_request = admission_state == 2;
    wire choose_health_probe = health_probe_request &&
        (!map_probe_valid || health_probe_turn);
    wire combined_map_valid = !health_probe_inflight && (map_probe_valid || health_probe_request);
    wire [PAGE_ADDR_WIDTH-1:0] combined_map_page = choose_health_probe ? admission_page_q : map_probe_page;
    assign map_probe_ready = !health_probe_inflight && !choose_health_probe && service_map_probe_ready;
    assign map_probe_response_valid = service_map_probe_response_valid && health_probe_inflight && !health_probe_admission;
    assign map_probe_bad = service_map_probe_bad;
    always @(posedge clk) if (reset_n && owner_probe_slot) begin
        admission_owner_ram_data <= page_owner[admission_page];
        admission_bypass_hit <= (owner_write_pending && owner_write_page == admission_page) ||
                                (owner_store_pending && owner_store_page == admission_page);
        admission_bypass_data <= owner_write_pending && owner_write_page == admission_page ?
                                 owner_write_data : owner_store_data;
    end
    always @(*) admission_owner_data =
        admission_bypass_hit ? admission_bypass_data : admission_owner_ram_data;
    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            admission_generation<=0; previous_barrier<=0; previous_map_ready<=0; probe_turn<=0;
            admission_state<=0; admission_page_q<=0; admission_id_q<=0; admission_start_generation<=0;
            admission_response_valid<=0; admission_response_page<=0; admission_response_id<=0;
            admission_response_ok<=0; admission_response_generation_gray<=0; admission_reject_q<=0;
            health_probe_inflight<=0; health_probe_admission<=0; health_probe_turn<=0;
        end else begin
            previous_barrier<=retirement_barrier_active; previous_map_ready<=map_ready;
            // The generation moves only on revocation. Allocation only grants
            // (pages are never freed and the frontier only advances), so a
            // positive admission stays true across it and an in-flight DMA
            // keeps its lease. A negative answer that allocation makes stale
            // is retried by ddr_page_admission_lookup (NEGATIVE_RETRY_CYCLES).
            if ((retirement_barrier_active && !previous_barrier) || retire_done_valid ||
                (previous_map_ready != map_ready)) admission_generation<=admission_generation+1'b1;
            admission_response_valid<=0;
            if (admission_valid && admission_state == 0 && !owner_probe_slot) probe_turn<=1;
            if (owner_probe_slot) probe_turn<=0;
            if (combined_map_valid && service_map_probe_ready) begin
                health_probe_inflight<=1; health_probe_admission<=choose_health_probe;
                health_probe_turn<=!choose_health_probe;
            end
            if (service_map_probe_response_valid && health_probe_inflight) health_probe_inflight<=0;
            case (admission_state)
                0: if(owner_probe_slot) begin
                    admission_page_q<=admission_page; admission_id_q<=admission_id;
                    admission_start_generation<=admission_generation; admission_state<=1;
                end
                // State 1 only registers the decision; state 4 acts on it. The
                // owner RAM output plus the compares gating every response
                // register was a thin afi_clk path (+0.373 ns, build obpVMG;
                // docs/TIMING_AUDIT.md). One cycle more per page admission.
                1: begin
                    admission_reject_q <= {1'b0,admission_page_q} >= PAGE_COUNT_EXT ||
                        {1'b0,admission_page_q} >= allocated_page_limit ||
                        admission_owner_data != CLIENT_INDEX_WIDTH'(1) ||
                        retirement_barrier_active || runtime_fault_valid;
                    admission_state<=4;
                end
                4: begin
                    if (admission_reject_q) begin
                        admission_response_page<=admission_page_q; admission_response_id<=admission_id_q;
                        admission_response_ok<=0; admission_response_generation_gray<=admission_generation_gray_now;
                        admission_response_valid<=1; admission_state<=0;
                    end else admission_state<=2;
                end
                2: if(combined_map_valid && choose_health_probe && service_map_probe_ready) admission_state<=3;
                3: if(service_map_probe_response_valid && health_probe_inflight && health_probe_admission) begin
                    admission_response_page<=admission_page_q; admission_response_id<=admission_id_q;
                    admission_response_ok<=!service_map_probe_bad && !retirement_barrier_active &&
                        !runtime_fault_valid && admission_generation==admission_start_generation;
                    admission_response_generation_gray<=admission_generation_gray_now;
                    admission_response_valid<=1; admission_state<=0;
                end
                default: admission_state<=0;
            endcase
        end
    end
`else
    wire owner_probe_slot = 1'b0;
`endif
`ifdef CATAPULT_DDR_LINE_FABRIC
`ifndef CATAPULT_PAGE_ADMISSION
    // The fast path's lease check is the admission generation; without it
    // the fast path would have no authority check.
    CATAPULT_DDR_LINE_FABRIC_requires_CATAPULT_PAGE_ADMISSION missing_macro();
`endif
    wire external_request_hold = external_hold;
    wire service_all_drained = all_clients_drained && external_drained;
`else
    wire external_request_hold = 1'b0;
    wire service_all_drained = all_clients_drained;
`endif
    assign service_request_ready = (ownership_state == OWNERSHIP_IDLE) && !owner_probe_slot &&
        startup_qualified && map_ready && !retirement_barrier_active &&
        !runtime_fault_valid && !external_request_hold;
    assign memory_service_request_valid =
        (ownership_state == OWNERSHIP_ISSUE);
    assign memory_service_request_write = saved_request_write;
    assign memory_service_request_page = saved_request_page;
    assign memory_service_request_word_in_page = saved_request_word_in_page;
    assign memory_service_request_writedata = saved_request_writedata;
    assign memory_service_request_byteenable = saved_request_byteenable;
    assign memory_service_response_ready =
        (ownership_state == OWNERSHIP_WAIT) && service_response_ready;
    assign service_response_valid =
        (ownership_state == OWNERSHIP_WAIT && memory_service_response_valid) ||
        (ownership_state == OWNERSHIP_REJECT);
    assign service_response_readdata =
        ownership_state == OWNERSHIP_WAIT ? memory_service_response_readdata :
        512'b0;
    assign service_response_error =
        ownership_state == OWNERSHIP_WAIT ? memory_service_response_error :
        ownership_reject_error;

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin owner_write_pending <= 1'b0; owner_store_pending <= 1'b0; end
        else begin
            owner_write_pending <= allocator_allocation_valid &&
                allocator_allocation_ready && allocator_allocation_success;
            owner_store_pending <= owner_write_pending;
        end
    end
    always @(posedge clk) begin
        owner_write_page <= allocator_allocation_page;
        owner_write_data <= allocation_owner;
        owner_store_page <= owner_write_page;
        owner_store_data <= owner_write_data;
        if (reset_n && owner_store_pending)
            page_owner[owner_store_page] <= owner_store_data;

        if (reset_n && ownership_state == OWNERSHIP_IDLE &&
            service_request_valid && service_request_ready) begin
            page_owner_ram_data <= page_owner[service_request_page];
            service_bypass_hit <= (owner_write_pending && owner_write_page == service_request_page) ||
                                  (owner_store_pending && owner_store_page == service_request_page);
            service_bypass_data <= owner_write_pending && owner_write_page == service_request_page ?
                                   owner_write_data : owner_store_data;
        end
    end

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            ownership_state <= OWNERSHIP_IDLE;
            saved_request_client <= {CLIENT_INDEX_WIDTH{1'b0}};
            saved_request_page <= {PAGE_ADDR_WIDTH{1'b0}};
            saved_allocation_frontier <= {(PAGE_ADDR_WIDTH+1){1'b0}};
            saved_request_write <= 1'b0;
            saved_request_word_in_page <= 6'b0;
            saved_request_writedata <= 512'b0;
            saved_request_byteenable <= 64'b0;
            ownership_reject_error <= 4'b0;
        end else begin
            case (ownership_state)
                OWNERSHIP_IDLE: begin
                    if (service_request_valid && service_request_ready) begin
                        saved_request_client <= service_request_client;
                        saved_request_page <= service_request_page;
                        saved_allocation_frontier <= allocated_page_limit;
                        saved_request_write <= service_request_write;
                        saved_request_word_in_page <= service_request_word_in_page;
                        saved_request_writedata <= service_request_writedata;
                        saved_request_byteenable <= service_request_byteenable;
                        ownership_state <= OWNERSHIP_LOOKUP;
                    end
                end
                OWNERSHIP_LOOKUP: begin
                    if (retirement_barrier_active) begin
                        ownership_reject_error <= 4'd3;
                        ownership_state <= OWNERSHIP_REJECT;
                    end else if ({1'b0, saved_request_page} >= PAGE_COUNT_EXT) begin
                        ownership_reject_error <= 4'd2;
                        ownership_state <= OWNERSHIP_REJECT;
                    end else if ({1'b0, saved_request_page} >= saved_allocation_frontier) begin
                        ownership_reject_error <= 4'd4;
                        ownership_state <= OWNERSHIP_REJECT;
                    end else if (page_owner_read_data != saved_request_client) begin
                        ownership_reject_error <= 4'd6;
                        ownership_state <= OWNERSHIP_REJECT;
                    end else begin
                        ownership_state <= OWNERSHIP_ISSUE;
                    end
                end
                OWNERSHIP_ISSUE: begin
                    if (retirement_barrier_active) begin
                        ownership_reject_error <= 4'd3;
                        ownership_state <= OWNERSHIP_REJECT;
                    end else if (memory_service_request_ready)
                        ownership_state <= OWNERSHIP_WAIT;
                end
                OWNERSHIP_WAIT: begin
                    if (memory_service_response_valid &&
                        memory_service_response_ready)
                        ownership_state <= OWNERSHIP_IDLE;
                end
                OWNERSHIP_REJECT: begin
                    if (service_response_ready)
                        ownership_state <= OWNERSHIP_IDLE;
                end
                default: ownership_state <= OWNERSHIP_IDLE;
            endcase
        end
    end

    // Allocation requests are serialized by the card allocator, so retain
    // each accepted request's client until its response is consumed. Start
    // after the last accepted client to provide round-robin service.
    always @* begin
        allocation_select_valid = 1'b0;
        allocation_select = allocation_rr;
        allocation_scan_index = 0;
        for (allocation_scan = 0; allocation_scan < CLIENT_COUNT;
             allocation_scan = allocation_scan + 1) begin
            allocation_scan_index = int'(allocation_rr);
            allocation_scan_index = allocation_scan_index + 1 + allocation_scan;
            if (allocation_scan_index >= CLIENT_COUNT)
                allocation_scan_index = allocation_scan_index - CLIENT_COUNT;
            if (!allocation_select_valid &&
                client_allocate_valid[allocation_scan_index]) begin
                allocation_select_valid = 1'b1;
                allocation_select = CLIENT_INDEX_WIDTH'(allocation_scan_index);
            end
        end
    end

    assign allocator_allocate_valid = !allocation_owner_valid &&
                                      allocation_select_valid;
    assign client_allocation_success = allocator_allocation_success;
    assign client_allocation_page = allocator_allocation_page;

    reg [CLIENT_COUNT-1:0] client_allocate_ready_int;
    reg [CLIENT_COUNT-1:0] client_allocation_valid_int;
    always @* begin
        client_allocate_ready_int = {CLIENT_COUNT{1'b0}};
        client_allocation_valid_int = {CLIENT_COUNT{1'b0}};
        if (!allocation_owner_valid && allocation_select_valid &&
            allocator_allocate_ready)
            client_allocate_ready_int[allocation_select] = 1'b1;
        if (allocation_owner_valid && allocator_allocation_valid)
            client_allocation_valid_int[allocation_owner] = 1'b1;
    end
    assign client_allocate_ready = client_allocate_ready_int;
    assign client_allocation_valid = client_allocation_valid_int;
    assign allocator_allocation_ready = allocation_owner_valid &&
        client_allocation_ready[allocation_owner];

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            allocation_owner_valid <= 1'b0;
            allocation_owner <= {CLIENT_INDEX_WIDTH{1'b0}};
            allocation_rr <= CLIENT_INDEX_WIDTH'(CLIENT_COUNT - 1);
        end else begin
            if (allocator_allocation_valid && allocator_allocation_ready) begin
                allocation_owner_valid <= 1'b0;
            end else if (allocator_allocate_valid && allocator_allocate_ready) begin
                allocation_owner_valid <= 1'b1;
                allocation_owner <= allocation_select;
                allocation_rr <= allocation_select;
            end
        end
    end

    ddr_application_client_mux #(
        .CLIENT_COUNT(CLIENT_COUNT),
        .PAGE_ADDR_WIDTH(PAGE_ADDR_WIDTH)
    ) client_mux (
        .clk(clk), .reset_n(reset_n),
        .retirement_barrier_active(retirement_barrier_active),
        .client_request_valid(client_request_valid),
        .client_request_ready(client_request_ready),
        .client_request_write(client_request_write),
        .client_request_page(client_request_page),
        .client_request_word_in_page(client_request_word_in_page),
        .client_request_writedata(client_request_writedata),
        .client_request_byteenable(client_request_byteenable),
        .client_response_valid(client_response_valid),
        .client_response_ready(client_response_ready),
        .client_response_readdata(client_response_readdata),
        .client_response_error(client_response_error),
        .service_request_valid(service_request_valid),
        .service_request_ready(service_request_ready),
        .service_request_client(service_request_client),
        .service_request_write(service_request_write),
        .service_request_page(service_request_page),
        .service_request_word_in_page(service_request_word_in_page),
        .service_request_writedata(service_request_writedata),
        .service_request_byteenable(service_request_byteenable),
        .service_response_valid(service_response_valid),
        .service_response_ready(service_response_ready),
        .service_response_readdata(service_response_readdata),
        .service_response_error(service_response_error),
        .all_clients_drained(all_clients_drained)
    );

    ddr_application_memory_service #(
        .PAGE_COUNT(PAGE_COUNT),
        .PAGE_ADDR_WIDTH(PAGE_ADDR_WIDTH),
        .COUNT_WIDTH(COUNT_WIDTH),
        .WORD_ADDR_WIDTH(WORD_ADDR_WIDTH)
    ) memory_service (
        .clk(clk), .reset_n(reset_n),
        .startup_qualified(startup_qualified),
        .allocate_valid(allocator_allocate_valid),
        .allocate_ready(allocator_allocate_ready),
        .allocation_valid(allocator_allocation_valid),
        .allocation_ready(allocator_allocation_ready),
        .allocation_success(allocator_allocation_success),
        .allocation_page(allocator_allocation_page), .exhausted(exhausted),
        .retire_valid(retire_valid), .retire_ready(retire_ready),
        .retire_page(retire_page),
        .retirement_notice_valid(retirement_notice_valid),
        .retirement_notice_ready(retirement_notice_ready),
        .retirement_notice_page(retirement_notice_page),
        .retire_done_valid(retire_done_valid),
        .retire_done_page(retire_done_page),
        .request_valid(memory_service_request_valid),
        .request_ready(memory_service_request_ready),
        .request_write(memory_service_request_write),
        .request_page(memory_service_request_page),
        .request_word_in_page(memory_service_request_word_in_page),
        .request_writedata(memory_service_request_writedata),
        .request_byteenable(memory_service_request_byteenable),
        .response_valid(memory_service_response_valid),
        .response_ready(memory_service_response_ready),
        .response_readdata(memory_service_response_readdata),
        .response_error(memory_service_response_error),
        .runtime_fault_valid(runtime_fault_valid),
        .runtime_fault_ready(runtime_fault_ready),
        .runtime_fault_page(runtime_fault_page),
        .memory_read(memory_read), .memory_write(memory_write),
        .memory_address(memory_address),
        .memory_writedata(memory_writedata),
        .memory_byteenable(memory_byteenable),
        .memory_waitrequest(memory_waitrequest),
        .memory_readdatavalid(memory_readdatavalid),
        .memory_readdata(memory_readdata),
        .memory_readdata_error(memory_readdata_error),
        .all_clients_drained(service_all_drained),
        .map_ready(map_ready), .bad_page_count(bad_page_count),
        .usable_page_count(usable_page_count),
        .allocated_page_limit(allocated_page_limit),
`ifdef CATAPULT_PAGE_ADMISSION
        .map_probe_valid(combined_map_valid), .map_probe_ready(service_map_probe_ready),
        .map_probe_page(combined_map_page),
        .map_probe_response_valid(service_map_probe_response_valid),
        .map_probe_bad(service_map_probe_bad),
`else
        .map_probe_valid(map_probe_valid), .map_probe_ready(map_probe_ready),
        .map_probe_page(map_probe_page),
        .map_probe_response_valid(map_probe_response_valid),
        .map_probe_bad(map_probe_bad),
`endif
        .retirement_barrier_active(retirement_barrier_active),
        .retirement_safe()
    );

endmodule

`default_nettype wire

`timescale 1ns/1ps
`default_nettype none

// Simulation-first composition of the per-card page allocator/map and the
// application access guard. It is not yet connected to the generated EMIF or
// platform supervisor. The retirement source must keep valid/page stable until
// ready; the map's completion pulse keeps the access barrier asserted through
// the actual bitmap update, not merely request acceptance.
module ddr_application_memory_service #(
    parameter integer PAGE_COUNT = 16,
    parameter integer PAGE_ADDR_WIDTH = $clog2(PAGE_COUNT),
    parameter integer COUNT_WIDTH = $clog2(PAGE_COUNT + 1),
    parameter integer WORD_ADDR_WIDTH = PAGE_ADDR_WIDTH + 6
) (
    input  wire                         clk,
    input  wire                         reset_n,
    input  wire                         startup_qualified,

    input  wire                         allocate_valid,
    output wire                         allocate_ready,
    output wire                         allocation_valid,
    input  wire                         allocation_ready,
    output wire                         allocation_success,
    output wire [PAGE_ADDR_WIDTH-1:0]   allocation_page,
    output wire                         exhausted,

    input  wire                         retire_valid,
    output wire                         retire_ready,
    input  wire [PAGE_ADDR_WIDTH-1:0]   retire_page,
    output wire                         retirement_notice_valid,
    input  wire                         retirement_notice_ready,
    output wire [PAGE_ADDR_WIDTH-1:0]   retirement_notice_page,
    output wire                         retire_done_valid,
    output wire [PAGE_ADDR_WIDTH-1:0]   retire_done_page,

    input  wire                         request_valid,
    output wire                         request_ready,
    input  wire                         request_write,
    input  wire [PAGE_ADDR_WIDTH-1:0]   request_page,
    input  wire [5:0]                   request_word_in_page,
    input  wire [511:0]                 request_writedata,
    input  wire [63:0]                  request_byteenable,
    output wire                         response_valid,
    input  wire                         response_ready,
    output wire [511:0]                 response_readdata,
    output wire [3:0]                   response_error,

    output wire                         runtime_fault_valid,
    input  wire                         runtime_fault_ready,
    output wire [PAGE_ADDR_WIDTH-1:0]   runtime_fault_page,

    output wire                         memory_read,
    output wire                         memory_write,
    output wire [WORD_ADDR_WIDTH-1:0]   memory_address,
    output wire [511:0]                 memory_writedata,
    output wire [63:0]                  memory_byteenable,
    input  wire                         memory_waitrequest,
    input  wire                         memory_readdatavalid,
    input  wire [511:0]                 memory_readdata,
    input  wire [3:0]                   memory_readdata_error,
    input  wire                         all_clients_drained,

    output wire                         map_ready,
    output wire [COUNT_WIDTH-1:0]       bad_page_count,
    output wire [COUNT_WIDTH-1:0]       usable_page_count,
    output wire [PAGE_ADDR_WIDTH:0]     allocated_page_limit,
    input  wire                         map_probe_valid,
    output wire                         map_probe_ready,
    input  wire [PAGE_ADDR_WIDTH-1:0]   map_probe_page,
    output wire                         map_probe_response_valid,
    output wire                         map_probe_bad,
    output wire                         retirement_barrier_active,
    output wire                         retirement_safe
);
    reg retirement_in_progress;
    wire allocator_retire_ready;
    wire guard_retire_safe;
    wire service_retire_valid = retire_valid && guard_retire_safe &&
                                !retirement_in_progress;
    wire guard_lookup_valid;
    wire guard_lookup_ready;
    wire [PAGE_ADDR_WIDTH-1:0] guard_lookup_page;
    wire guard_lookup_response_valid;
    wire guard_lookup_bad;
    wire allocator_lookup_response_valid;
    wire allocator_lookup_bad;

    assign retirement_barrier_active = retire_valid || retirement_in_progress;
    assign retirement_safe = guard_retire_safe;
    assign retire_ready = allocator_retire_ready && guard_retire_safe &&
                          !retirement_in_progress;

    ddr_page_allocator #(
        .PAGE_COUNT(PAGE_COUNT),
        .PAGE_ADDR_WIDTH(PAGE_ADDR_WIDTH),
        .COUNT_WIDTH(COUNT_WIDTH)
    ) allocator (
        .clk(clk), .reset_n(reset_n),
        .startup_qualified(startup_qualified),
        .allocate_valid(allocate_valid), .allocate_ready(allocate_ready),
        .allocation_valid(allocation_valid),
        .allocation_ready(allocation_ready),
        .allocation_success(allocation_success),
        .allocation_page(allocation_page),
        .retire_valid(service_retire_valid),
        .retire_ready(allocator_retire_ready), .retire_page(retire_page),
        .retirement_notice_valid(retirement_notice_valid),
        .retirement_notice_ready(retirement_notice_ready),
        .retirement_notice_page(retirement_notice_page),
        .map_ready(map_ready), .bad_page_count(bad_page_count),
        .usable_page_count(usable_page_count),
        .allocated_page_limit(allocated_page_limit), .exhausted(exhausted),
        .health_lookup_valid(guard_lookup_valid),
        .health_lookup_ready(guard_lookup_ready),
        .health_lookup_page(guard_lookup_page),
        .health_lookup_response_valid(allocator_lookup_response_valid),
        .health_lookup_bad(allocator_lookup_bad),
        .map_probe_valid(map_probe_valid), .map_probe_ready(map_probe_ready),
        .map_probe_page(map_probe_page),
        .map_probe_response_valid(map_probe_response_valid),
        .map_probe_bad(map_probe_bad),
        .retire_done_valid(retire_done_valid),
        .retire_done_page(retire_done_page)
    );

    ddr_page_access_guard #(
        .PAGE_COUNT(PAGE_COUNT),
        .PAGE_ADDR_WIDTH(PAGE_ADDR_WIDTH),
        .WORD_ADDR_WIDTH(WORD_ADDR_WIDTH)
    ) access_guard (
        .clk(clk), .reset_n(reset_n),
        .startup_qualified(startup_qualified), .map_ready(map_ready),
        .allocated_page_limit(allocated_page_limit),
        .request_valid(request_valid), .request_ready(request_ready),
        .request_write(request_write), .request_page(request_page),
        .request_word_in_page(request_word_in_page),
        .request_writedata(request_writedata),
        .request_byteenable(request_byteenable),
        .response_valid(response_valid), .response_ready(response_ready),
        .response_readdata(response_readdata),
        .response_error(response_error),
        .runtime_fault_valid(runtime_fault_valid),
        .runtime_fault_ready(runtime_fault_ready),
        .runtime_fault_page(runtime_fault_page),
        .map_lookup_valid(guard_lookup_valid),
        .map_lookup_ready(guard_lookup_ready),
        .map_lookup_page(guard_lookup_page),
        .map_lookup_response_valid(allocator_lookup_response_valid),
        .map_lookup_bad(allocator_lookup_bad),
        .retirement_barrier_valid(retirement_barrier_active),
        .retirement_safe(guard_retire_safe),
        .all_clients_drained(all_clients_drained),
        .memory_read(memory_read), .memory_write(memory_write),
        .memory_address(memory_address),
        .memory_writedata(memory_writedata),
        .memory_byteenable(memory_byteenable),
        .memory_waitrequest(memory_waitrequest),
        .memory_readdatavalid(memory_readdatavalid),
        .memory_readdata(memory_readdata),
        .memory_readdata_error(memory_readdata_error)
    );

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            retirement_in_progress <= 1'b0;
        end else begin
            if (retire_done_valid)
                retirement_in_progress <= 1'b0;
            if (retire_valid && retire_ready)
                retirement_in_progress <= 1'b1;
        end
    end

endmodule

`default_nettype wire

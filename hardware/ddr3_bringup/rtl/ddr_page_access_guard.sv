`timescale 1ns/1ps
`default_nettype none

// Single-outstanding 64-byte application access guard for the 512-bit DDR
// user port. The caller supplies a physical page previously allocated by the
// card. The monotonic allocation frontier rejects pages that have never been
// granted; every granted page is also checked against the initialized
// bad-page map before it reaches DDR. A retirement barrier blocks new requests and waits for the
// all_clients_drained contract before committing a runtime retirement. That
// contract is not a physical EMIF queue-empty indication.
//
// This is an interface prototype, not yet connected to the production EMIF or
// allocator. The page-map lookup port must be arbitrated with allocation
// lookups, and all application clients must pass through equivalent guards.
module ddr_page_access_guard #(
    parameter integer PAGE_COUNT = 16,
    parameter integer PAGE_ADDR_WIDTH = $clog2(PAGE_COUNT),
    parameter integer WORD_ADDR_WIDTH = PAGE_ADDR_WIDTH + 6
) (
    input  wire                         clk,
    input  wire                         reset_n,
    input  wire                         startup_qualified,
    input  wire                         map_ready,
    input  wire [PAGE_ADDR_WIDTH:0]     allocated_page_limit,

    input  wire                         request_valid,
    output wire                         request_ready,
    input  wire                         request_write,
    input  wire [PAGE_ADDR_WIDTH-1:0]   request_page,
    input  wire [5:0]                   request_word_in_page,
    input  wire [511:0]                 request_writedata,
    input  wire [63:0]                  request_byteenable,
    output reg                          response_valid,
    input  wire                         response_ready,
    output reg  [511:0]                 response_readdata,
    output reg  [3:0]                   response_error,

    // The generated Catapult EMIF repeats its DBE indication across all four
    // error bits. Hold the fault and its page until the runtime manager accepts
    // it; no later client request is admitted while this slot is occupied.
    output wire                         runtime_fault_valid,
    input  wire                         runtime_fault_ready,
    output wire [PAGE_ADDR_WIDTH-1:0]   runtime_fault_page,

    output wire                         map_lookup_valid,
    input  wire                         map_lookup_ready,
    output wire [PAGE_ADDR_WIDTH-1:0]   map_lookup_page,
    input  wire                         map_lookup_response_valid,
    input  wire                         map_lookup_bad,

    input  wire                         retirement_barrier_valid,
    output wire                         retirement_safe,
    input  wire                         all_clients_drained,

    output wire                         memory_read,
    output wire                         memory_write,
    output wire [WORD_ADDR_WIDTH-1:0]   memory_address,
    output wire [511:0]                 memory_writedata,
    output wire [63:0]                  memory_byteenable,
    input  wire                         memory_waitrequest,
    input  wire                         memory_readdatavalid,
    input  wire [511:0]                 memory_readdata,
    input  wire [3:0]                   memory_readdata_error
);
    localparam [2:0] IDLE          = 3'd0;
    localparam [2:0] LOOKUP_ISSUE  = 3'd1;
    localparam [2:0] LOOKUP_WAIT   = 3'd2;
    localparam [2:0] MEMORY_ISSUE  = 3'd4;
    localparam [2:0] READ_WAIT     = 3'd5;
    localparam [2:0] RESPONSE      = 3'd6;
    localparam [3:0] ERROR_BAD_PAGE = 4'd1;
    localparam [3:0] ERROR_RANGE   = 4'd2;
    localparam [3:0] ERROR_RETRY   = 4'd3;
    localparam [3:0] ERROR_NOT_ALLOCATED = 4'd4;
    localparam [PAGE_ADDR_WIDTH:0] PAGE_COUNT_EXT =
        (PAGE_ADDR_WIDTH + 1)'(PAGE_COUNT);

    reg [2:0] state;
    reg request_write_q;
    reg [PAGE_ADDR_WIDTH-1:0] request_page_q;
    reg [5:0] request_word_in_page_q;
    reg [511:0] request_writedata_q;
    reg [63:0] request_byteenable_q;
    reg runtime_fault_pending;
    reg [PAGE_ADDR_WIDTH-1:0] runtime_fault_page_q;

    wire [PAGE_ADDR_WIDTH:0] request_page_ext = {1'b0, request_page};
    wire [PAGE_ADDR_WIDTH:0] pending_page_ext = {1'b0, request_page_q};
    wire request_page_in_range = request_page_ext < PAGE_COUNT_EXT;
    wire pending_page_in_range = pending_page_ext < PAGE_COUNT_EXT;
    wire request_page_allocated = request_page_ext < allocated_page_limit;
    wire pending_page_allocated = pending_page_ext < allocated_page_limit;

    assign request_ready = reset_n && startup_qualified && map_ready &&
                           (state == IDLE) && !retirement_barrier_valid &&
                           !runtime_fault_pending;
    assign runtime_fault_valid = runtime_fault_pending;
    assign runtime_fault_page = runtime_fault_page_q;
    assign map_lookup_valid = (state == LOOKUP_ISSUE) &&
                              !retirement_barrier_valid &&
                              pending_page_in_range;
    assign map_lookup_page = request_page_q;
    assign memory_read = (state == MEMORY_ISSUE) && !request_write_q &&
                         !retirement_barrier_valid;
    assign memory_write = (state == MEMORY_ISSUE) && request_write_q &&
                          !retirement_barrier_valid;
    assign memory_address = {request_page_q, request_word_in_page_q};
    assign memory_writedata = request_writedata_q;
    assign memory_byteenable = request_byteenable_q;
    assign retirement_safe = retirement_barrier_valid && all_clients_drained &&
                             (state == IDLE);

    // response_readdata has its own, simple load enable: cleared every cycle
    // in IDLE (so every error response carries zero data) and loaded only
    // with read data in READ_WAIT. It is read only with response_valid.
    // Clearing it in each error branch made its 512-bit enable depend on the
    // page-limit compares and, earlier, on the EMIF's waitrequest (builds
    // 0xdEnb, obpVMG: worst afi_clk path, +0.333 ns; docs/TIMING_AUDIT.md).
    always @(posedge clk or negedge reset_n) begin
        if (!reset_n)
            response_readdata <= 512'b0;
        else if (state == IDLE)
            response_readdata <= 512'b0;
        else if (state == READ_WAIT && memory_readdatavalid)
            // Fatal ECC payload is unusable: never return corrupted bytes.
            response_readdata <= memory_readdata_error == 4'hf ? 512'b0 : memory_readdata;
    end

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            state <= IDLE;
            request_write_q <= 1'b0;
            request_page_q <= {PAGE_ADDR_WIDTH{1'b0}};
            request_word_in_page_q <= 6'b0;
            request_writedata_q <= 512'b0;
            request_byteenable_q <= 64'b0;
            response_valid <= 1'b0;
            response_error <= 4'b0;
            runtime_fault_pending <= 1'b0;
            runtime_fault_page_q <= {PAGE_ADDR_WIDTH{1'b0}};
        end else begin
            if (runtime_fault_pending && runtime_fault_ready)
                runtime_fault_pending <= 1'b0;
            case (state)
                IDLE: begin
                    if (request_valid && request_ready) begin
                        request_write_q <= request_write;
                        request_page_q <= request_page;
                        request_word_in_page_q <= request_word_in_page;
                        request_writedata_q <= request_writedata;
                        request_byteenable_q <= request_byteenable;
                        response_error <= 4'b0;
                        if (!request_page_in_range) begin
                            response_error <= ERROR_RANGE;
                            response_valid <= 1'b1;
                            state <= RESPONSE;
                        end else if (!request_page_allocated) begin
                            response_error <= ERROR_NOT_ALLOCATED;
                            response_valid <= 1'b1;
                            state <= RESPONSE;
                        end else begin
                            state <= LOOKUP_ISSUE;
                        end
                    end
                end

                LOOKUP_ISSUE: begin
                    if (retirement_barrier_valid) begin
                        response_error <= ERROR_RETRY;
                        response_valid <= 1'b1;
                        state <= RESPONSE;
                    end else if (!pending_page_allocated) begin
                        response_error <= ERROR_NOT_ALLOCATED;
                        response_valid <= 1'b1;
                        state <= RESPONSE;
                    end else if (map_lookup_valid && map_lookup_ready) begin
                        state <= LOOKUP_WAIT;
                    end
                end

                LOOKUP_WAIT: begin
                    if (retirement_barrier_valid) begin
                        // The request has not reached DDR. Return a transient
                        // retry so retirement can drain every client. The
                        // outstanding map response may be safely discarded.
                        response_error <= ERROR_RETRY;
                        response_valid <= 1'b1;
                        state <= RESPONSE;
                    end else if (map_lookup_response_valid) begin
                        if (map_lookup_bad) begin
                            response_error <= ERROR_BAD_PAGE;
                            response_valid <= 1'b1;
                            state <= RESPONSE;
                        end else begin
                            state <= MEMORY_ISSUE;
                        end
                    end
                end

                MEMORY_ISSUE: begin
                    if (retirement_barrier_valid) begin
                        // No Avalon transfer was accepted; cancel this
                        // request so retirement cannot deadlock behind it.
                        response_error <= ERROR_RETRY;
                        response_valid <= 1'b1;
                        state <= RESPONSE;
                    end else if (!memory_waitrequest) begin
                        if (request_write_q) begin
                            response_error <= 4'b0;
                            response_valid <= 1'b1;
                            state <= RESPONSE;
                        end else begin
                            state <= READ_WAIT;
                        end
                    end
                end

                READ_WAIT: begin
                    if (memory_readdatavalid) begin
                        // Fatal ECC payload is unusable. Keep the error and page
                        // attribution, but never return corrupted bytes as data.
                        response_error <= memory_readdata_error;
                        response_valid <= 1'b1;
                        if (memory_readdata_error == 4'hf) begin
                            runtime_fault_pending <= 1'b1;
                            runtime_fault_page_q <= request_page_q;
                        end
                        state <= RESPONSE;
                    end
                end

                RESPONSE: begin
                    if (response_valid && response_ready) begin
                        response_valid <= 1'b0;
                        state <= IDLE;
                    end
                end

                default: begin
                    state <= IDLE;
                    response_valid <= 1'b0;
                    response_error <= ERROR_RANGE;
                end
            endcase
        end
    end

endmodule

`default_nettype wire

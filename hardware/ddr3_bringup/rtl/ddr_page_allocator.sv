`default_nettype none

// Startup-qualified monotonic page allocator backed by the card-resident bad
// page map. A granted page is never handed out a second time. Runtime retire
// events for a previously granted page are held as an application notice; the
// application must recover its data or report loss before acknowledging it.
// This block does not provide logical-to-physical remapping or page freeing.
module ddr_page_allocator #(
    parameter integer PAGE_COUNT = 16,
    parameter integer PAGE_ADDR_WIDTH = $clog2(PAGE_COUNT),
    parameter integer COUNT_WIDTH = $clog2(PAGE_COUNT + 1)
) (
    input  wire                       clk,
    input  wire                       reset_n,
    input  wire                       startup_qualified,

    input  wire                       allocate_valid,
    output wire                       allocate_ready,
    output wire                       allocation_valid,
    input  wire                       allocation_ready,
    output reg                        allocation_success,
    output reg  [PAGE_ADDR_WIDTH-1:0] allocation_page,

    input  wire                       retire_valid,
    output wire                       retire_ready,
    input  wire [PAGE_ADDR_WIDTH-1:0] retire_page,
    output reg                        retirement_notice_valid,
    input  wire                       retirement_notice_ready,
    output reg  [PAGE_ADDR_WIDTH-1:0] retirement_notice_page,

    output wire                       map_ready,
    output wire [COUNT_WIDTH-1:0]     bad_page_count,
    output wire [COUNT_WIDTH-1:0]     usable_page_count,
    // All healthy pages below this monotonic frontier have been granted.
    // Retired pages inside the range remain blocked by the bad-page map.
    output wire [PAGE_ADDR_WIDTH:0]   allocated_page_limit,
    output reg                        exhausted,

    input  wire                       health_lookup_valid,
    output wire                       health_lookup_ready,
    input  wire [PAGE_ADDR_WIDTH-1:0] health_lookup_page,
    output wire                       health_lookup_response_valid,
    output wire                       health_lookup_bad,
    input  wire                       map_probe_valid,
    output wire                       map_probe_ready,
    input  wire [PAGE_ADDR_WIDTH-1:0] map_probe_page,
    output wire                       map_probe_response_valid,
    output wire                       map_probe_bad,
    output wire                       retire_done_valid,
    output wire [PAGE_ADDR_WIDTH-1:0] retire_done_page
);
    localparam [1:0] IDLE = 2'd0;
    localparam [1:0] LOOKUP_ISSUE = 2'd1;
    localparam [1:0] LOOKUP_WAIT = 2'd2;
    localparam [1:0] RESPONSE = 2'd3;
    localparam [PAGE_ADDR_WIDTH:0] PAGE_COUNT_EXT =
        (PAGE_ADDR_WIDTH + 1)'(PAGE_COUNT);
    localparam [PAGE_ADDR_WIDTH-1:0] LAST_PAGE =
        PAGE_ADDR_WIDTH'(PAGE_COUNT - 1);

    reg [1:0] state;
    reg [PAGE_ADDR_WIDTH-1:0] candidate_page;
    wire [PAGE_ADDR_WIDTH-1:0] allocator_lookup_page;
    wire allocator_lookup_valid;
    wire allocator_lookup_ready;
    wire allocator_lookup_response_valid;
    wire allocator_lookup_bad;
    wire [PAGE_ADDR_WIDTH-1:0] map_lookup_page;
    wire map_lookup_valid;
    wire map_lookup_ready;
    wire map_lookup_response_valid;
    wire map_lookup_bad;
    wire map_retire_ready;
    wire map_retire_response_valid;
    wire [PAGE_ADDR_WIDTH-1:0] map_retire_response_page;
    wire [COUNT_WIDTH-1:0] map_bad_count;
    reg map_lookup_busy;
    reg [1:0] map_lookup_owner;
    reg [1:0] last_map_lookup_owner;
    reg select_allocator_lookup;
    reg select_health_lookup;
    reg select_map_probe;
    reg [PAGE_ADDR_WIDTH-1:0] selected_map_lookup_page;
    wire notice_slot_available = !retirement_notice_valid ||
                                 retirement_notice_ready;
    wire retirement_is_allocated = retire_page < candidate_page;
    wire retirement_notice_block = retire_valid && retirement_is_allocated &&
                                   !notice_slot_available;
    wire accepted_retirement = retire_valid && retire_ready;
    wire reject_pending_allocation = accepted_retirement &&
        (state == RESPONSE) && allocation_success &&
        (retire_page == allocation_page);

    assign allocator_lookup_valid = (state == LOOKUP_ISSUE) &&
                                    startup_qualified;
    assign allocator_lookup_page = candidate_page;
    // Round-robin among allocation, guarded application lookups, and the
    // read-only host map probe. Retirements still have priority in the map.
    always @* begin
        select_allocator_lookup = 1'b0;
        select_health_lookup = 1'b0;
        select_map_probe = 1'b0;
        selected_map_lookup_page = allocator_lookup_page;
        if (!map_lookup_busy) begin
            case (last_map_lookup_owner)
                2'd0: begin
                    if (health_lookup_valid) begin
                        select_health_lookup = 1'b1;
                        selected_map_lookup_page = health_lookup_page;
                    end else if (map_probe_valid && startup_qualified) begin
                        select_map_probe = 1'b1;
                        selected_map_lookup_page = map_probe_page;
                    end else if (allocator_lookup_valid) begin
                        select_allocator_lookup = 1'b1;
                        selected_map_lookup_page = allocator_lookup_page;
                    end
                end
                2'd1: begin
                    if (map_probe_valid && startup_qualified) begin
                        select_map_probe = 1'b1;
                        selected_map_lookup_page = map_probe_page;
                    end else if (allocator_lookup_valid) begin
                        select_allocator_lookup = 1'b1;
                        selected_map_lookup_page = allocator_lookup_page;
                    end else if (health_lookup_valid) begin
                        select_health_lookup = 1'b1;
                        selected_map_lookup_page = health_lookup_page;
                    end
                end
                default: begin
                    if (allocator_lookup_valid) begin
                        select_allocator_lookup = 1'b1;
                        selected_map_lookup_page = allocator_lookup_page;
                    end else if (health_lookup_valid) begin
                        select_health_lookup = 1'b1;
                        selected_map_lookup_page = health_lookup_page;
                    end else if (map_probe_valid && startup_qualified) begin
                        select_map_probe = 1'b1;
                        selected_map_lookup_page = map_probe_page;
                    end
                end
            endcase
        end
    end
    assign map_lookup_valid = select_health_lookup || select_allocator_lookup ||
                              select_map_probe;
    assign map_lookup_page = selected_map_lookup_page;
    assign allocator_lookup_ready = select_allocator_lookup &&
                                    map_lookup_ready;
    assign health_lookup_ready = select_health_lookup && map_lookup_ready;
    assign map_probe_ready = select_map_probe && map_lookup_ready;
    assign allocator_lookup_response_valid = map_lookup_response_valid &&
                                             (map_lookup_owner == 2'd0);
    assign allocator_lookup_bad = map_lookup_bad;
    assign health_lookup_response_valid = map_lookup_response_valid &&
                                          (map_lookup_owner == 2'd1);
    assign health_lookup_bad = map_lookup_bad;
    assign map_probe_response_valid = map_lookup_response_valid &&
                                      (map_lookup_owner == 2'd2);
    assign map_probe_bad = map_lookup_bad;
    assign retire_done_valid = map_retire_response_valid;
    assign retire_done_page = map_retire_response_page;
    assign allocate_ready = map_ready && startup_qualified && (state == IDLE) &&
                            !retirement_notice_block;
    assign allocation_valid = (state == RESPONSE) && startup_qualified &&
                              !reject_pending_allocation &&
                              !retirement_notice_block;
    assign retire_ready = map_retire_ready &&
        (!retirement_is_allocated || notice_slot_available);
    assign map_ready = map_ready_internal;
    assign bad_page_count = map_bad_count;
    assign usable_page_count = COUNT_WIDTH'(PAGE_COUNT) - map_bad_count;
    assign allocated_page_limit = exhausted ? PAGE_COUNT_EXT :
                                  {1'b0, candidate_page};
    assign map_bad_count = unique_bad_pages;

    wire map_ready_internal;
    wire map_retire_valid = retire_valid &&
        (!retirement_is_allocated || notice_slot_available);
    wire [COUNT_WIDTH-1:0] unique_bad_pages;

    ddr_bad_page_map #(
        .PAGE_COUNT(PAGE_COUNT),
        .PAGE_ADDR_WIDTH(PAGE_ADDR_WIDTH),
        .COUNT_WIDTH(COUNT_WIDTH)
    ) bad_map (
        .clk(clk), .reset_n(reset_n), .map_ready(map_ready_internal),
        .retire_valid(map_retire_valid), .retire_ready(map_retire_ready),
        .retire_page(retire_page),
        .retire_response_valid(map_retire_response_valid),
        .retire_response_page(map_retire_response_page),
        .lookup_valid(map_lookup_valid), .lookup_ready(map_lookup_ready),
        .lookup_page(map_lookup_page),
        .lookup_response_valid(map_lookup_response_valid),
        .lookup_bad(map_lookup_bad), .unique_bad_pages(unique_bad_pages)
    );

    // Allocation and client traffic share the single synchronous-read bitmap
    // port. Round-robin selection prevents either client from starving while
    // the request owner is retained through the delayed map response.
    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            map_lookup_busy <= 1'b0;
            map_lookup_owner <= 2'd0;
            last_map_lookup_owner <= 2'd2;
        end else begin
            if (map_lookup_valid && map_lookup_ready) begin
                map_lookup_busy <= 1'b1;
                if (select_allocator_lookup) begin
                    map_lookup_owner <= 2'd0;
                    last_map_lookup_owner <= 2'd0;
                end else if (select_health_lookup) begin
                    map_lookup_owner <= 2'd1;
                    last_map_lookup_owner <= 2'd1;
                end else begin
                    map_lookup_owner <= 2'd2;
                    last_map_lookup_owner <= 2'd2;
                end
            end
            if (map_lookup_response_valid)
                map_lookup_busy <= 1'b0;
        end
    end

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            state <= IDLE;
            candidate_page <= {PAGE_ADDR_WIDTH{1'b0}};
            allocation_page <= {PAGE_ADDR_WIDTH{1'b0}};
            allocation_success <= 1'b0;
            exhausted <= 1'b0;
            retirement_notice_valid <= 1'b0;
            retirement_notice_page <= {PAGE_ADDR_WIDTH{1'b0}};
        end else begin
            if (retirement_notice_valid && retirement_notice_ready)
                retirement_notice_valid <= 1'b0;

            if (accepted_retirement && retirement_is_allocated) begin
                retirement_notice_valid <= 1'b1;
                retirement_notice_page <= retire_page;
            end

            if (reject_pending_allocation)
                allocation_success <= 1'b0;

            case (state)
                IDLE: begin
                    if (allocate_valid && allocate_ready) begin
                        if (exhausted) begin
                            allocation_success <= 1'b0;
                            state <= RESPONSE;
                        end else begin
                            state <= LOOKUP_ISSUE;
                        end
                    end
                end
                LOOKUP_ISSUE: begin
                    if (allocator_lookup_valid && allocator_lookup_ready)
                        state <= LOOKUP_WAIT;
                end
                LOOKUP_WAIT: begin
                    if (allocator_lookup_response_valid) begin
                        if (allocator_lookup_bad) begin
                            if (candidate_page == LAST_PAGE) begin
                                exhausted <= 1'b1;
                                allocation_success <= 1'b0;
                                state <= RESPONSE;
                            end else begin
                                candidate_page <= candidate_page + 1'b1;
                                state <= LOOKUP_ISSUE;
                            end
                        end else begin
                            allocation_page <= candidate_page;
                            allocation_success <= 1'b1;
                            state <= RESPONSE;
                        end
                    end
                end
                RESPONSE: begin
                    if (allocation_valid && allocation_ready) begin
                        state <= IDLE;
                        if (allocation_success) begin
                            if (allocation_page == LAST_PAGE) begin
                                exhausted <= 1'b1;
                            end else begin
                                candidate_page <= allocation_page + 1'b1;
                            end
                        end
                    end
                end
                default: begin
                    state <= IDLE;
                    allocation_success <= 1'b0;
                end
            endcase
        end
    end

endmodule

`default_nettype wire

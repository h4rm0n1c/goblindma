`timescale 1ns/1ps
`default_nettype none

// Card-resident bad-page bitmap for a 512-bit (64-byte) DDR user interface.
// The table is cleared serially after reset so the array itself can infer
// block RAM without a reset on every stored bit. Requests stay blocked until
// the clear has completed.
module ddr_bad_page_map #(
    parameter integer PAGE_COUNT = 16,
    parameter integer PAGE_ADDR_WIDTH = $clog2(PAGE_COUNT),
    parameter integer COUNT_WIDTH = $clog2(PAGE_COUNT + 1)
) (
    input  wire                     clk,
    input  wire                     reset_n,
    output reg                      map_ready,

    input  wire                     retire_valid,
    output wire                     retire_ready,
    input  wire [PAGE_ADDR_WIDTH-1:0] retire_page,
    output reg                      retire_response_valid,
    output reg  [PAGE_ADDR_WIDTH-1:0] retire_response_page,

    input  wire                     lookup_valid,
    output wire                     lookup_ready,
    input  wire [PAGE_ADDR_WIDTH-1:0] lookup_page,
    output reg                      lookup_response_valid,
    output reg                      lookup_bad,

    output reg [COUNT_WIDTH-1:0]    unique_bad_pages
);

    localparam [2:0] IDLE = 3'd0;
    localparam [2:0] RETIRE_READ = 3'd1;
    localparam [2:0] RETIRE_CHECK = 3'd2;
    localparam [2:0] RETIRE_WRITE = 3'd3;
    localparam [2:0] LOOKUP_READ = 3'd4;
    localparam [2:0] LOOKUP_RESPONSE = 3'd5;
    localparam [PAGE_ADDR_WIDTH-1:0] LAST_PAGE_INDEX =
        PAGE_ADDR_WIDTH'(PAGE_COUNT - 1);

    (* ramstyle = "M20K" *) reg bad_page [0:PAGE_COUNT-1];
    reg [PAGE_ADDR_WIDTH-1:0] init_index;
    // Read and write address of the 1M x 1 bad_page RAM (64 M20Ks): capped
    // fanout, as owner_write_page in ddr_multi_client_memory_service (PR base
    // fit y7tGvK: -0.438 ns, a 5.1 ns route with 0 logic levels).
    (* altera_attribute = "-name MAX_FANOUT 16" *) reg [PAGE_ADDR_WIDTH-1:0] pending_page;
    reg [2:0] state;
    reg map_read_data;
    wire map_read_enable = reset_n && map_ready &&
        ((state == RETIRE_READ) || (state == LOOKUP_READ));

    assign retire_ready = map_ready && (state == IDLE);
    // Retirement wins if both ports request the single bitmap memory port.
    // The lookup client must hold lookup_valid until lookup_ready is high.
    // An accepted lookup returns a one-cycle response after the synchronous
    // M20K read; retirement is serialized through read/check/write states.
    assign lookup_ready = map_ready && (state == IDLE) && !retire_valid;

    // Keep the bitmap out of the resettable control process. The single
    // registered read port and synchronous writes allow Quartus to infer
    // M20K RAM for the production-sized table.
    always @(posedge clk) begin
        if (reset_n) begin
            if (!map_ready)
                bad_page[init_index] <= 1'b0;
            else if (state == RETIRE_WRITE)
                bad_page[pending_page] <= 1'b1;

            if (map_read_enable)
                map_read_data <= bad_page[pending_page];
        end
    end

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            map_ready <= 1'b0;
            init_index <= {PAGE_ADDR_WIDTH{1'b0}};
            pending_page <= {PAGE_ADDR_WIDTH{1'b0}};
            state <= IDLE;
            lookup_response_valid <= 1'b0;
            lookup_bad <= 1'b0;
            unique_bad_pages <= {COUNT_WIDTH{1'b0}};
            retire_response_valid <= 1'b0;
            retire_response_page <= {PAGE_ADDR_WIDTH{1'b0}};
        end else begin
            lookup_response_valid <= 1'b0;
            retire_response_valid <= 1'b0;

            if (!map_ready) begin
                if (init_index == LAST_PAGE_INDEX) begin
                    map_ready <= 1'b1;
                end else begin
                    init_index <= init_index + 1'b1;
                end
            end else begin
                case (state)
                    IDLE: begin
                        if (retire_valid) begin
                            pending_page <= retire_page;
                            state <= RETIRE_READ;
                        end else if (lookup_valid) begin
                            pending_page <= lookup_page;
                            state <= LOOKUP_READ;
                        end
                    end
                    RETIRE_READ: begin
                        state <= RETIRE_CHECK;
                    end
                    RETIRE_CHECK: begin
                        if (map_read_data) begin
                            retire_response_page <= pending_page;
                            retire_response_valid <= 1'b1;
                            state <= IDLE;
                        end else begin
                            state <= RETIRE_WRITE;
                        end
                    end
                    RETIRE_WRITE: begin
                        unique_bad_pages <= unique_bad_pages + 1'b1;
                        retire_response_page <= pending_page;
                        retire_response_valid <= 1'b1;
                        state <= IDLE;
                    end
                    LOOKUP_READ: state <= LOOKUP_RESPONSE;
                    LOOKUP_RESPONSE: begin
                        lookup_bad <= map_read_data;
                        lookup_response_valid <= 1'b1;
                        state <= IDLE;
                    end
                    default: state <= IDLE;
                endcase
            end
        end
    end

endmodule

`default_nettype wire

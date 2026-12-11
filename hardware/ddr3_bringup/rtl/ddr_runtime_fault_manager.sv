`timescale 1ns/1ps
`default_nettype none

// Convert a held, page-attributed uncorrectable-read report into a runtime
// allocator retirement. The caller must route retire_done from the same
// allocator/service instance and preserve retired_valid/page for host health
// reporting. This does not reconstruct data lost to a DBE.
module ddr_runtime_fault_manager #(
    parameter integer PAGE_ADDR_WIDTH = 20,
    parameter integer TIMEOUT_CYCLES = 100_000
) (
    input  wire                       clk,
    input  wire                       reset_n,
    input  wire                       fault_valid,
    output wire                       fault_ready,
    input  wire [PAGE_ADDR_WIDTH-1:0] fault_page,

    output wire                       retire_valid,
    input  wire                       retire_ready,
    output wire [PAGE_ADDR_WIDTH-1:0] retire_page,
    input  wire                       retire_done_valid,
    input  wire [PAGE_ADDR_WIDTH-1:0] retire_done_page,

    output wire                       retired_valid,
    input  wire                       retired_ready,
    output wire [PAGE_ADDR_WIDTH-1:0] retired_page,
    output wire                       busy,
    output reg                        failed
);
    localparam [1:0] IDLE       = 2'd0;
    localparam [1:0] RETIRE     = 2'd1;
    localparam [1:0] WAIT_DONE  = 2'd2;
    localparam [1:0] REPORT     = 2'd3;

    reg [1:0] state;
    reg [PAGE_ADDR_WIDTH-1:0] page_q;
    reg [31:0] watchdog;

    assign fault_ready = (state == IDLE) && !failed;
    assign retire_valid = (state == RETIRE);
    assign retire_page = page_q;
    assign retired_valid = (state == REPORT);
    assign retired_page = page_q;
    assign busy = (state != IDLE);

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            state <= IDLE;
            page_q <= {PAGE_ADDR_WIDTH{1'b0}};
            watchdog <= 32'd0;
            failed <= 1'b0;
        end else if (failed) begin
            state <= IDLE;
            watchdog <= 32'd0;
        end else begin
            case (state)
                IDLE: begin
                    watchdog <= 32'd0;
                    if (fault_valid && fault_ready) begin
                        page_q <= fault_page;
                        state <= RETIRE;
                    end
                end

                RETIRE: begin
                    if (retire_valid && retire_ready) begin
                        watchdog <= 32'd0;
                        state <= WAIT_DONE;
                    end else if (watchdog >= TIMEOUT_CYCLES - 1) begin
                        failed <= 1'b1;
                    end else begin
                        watchdog <= watchdog + 1'b1;
                    end
                end

                WAIT_DONE: begin
                    if (retire_done_valid) begin
                        if (retire_done_page == page_q) begin
                            watchdog <= 32'd0;
                            state <= REPORT;
                        end else begin
                            failed <= 1'b1;
                        end
                    end else if (watchdog >= TIMEOUT_CYCLES - 1) begin
                        failed <= 1'b1;
                    end else begin
                        watchdog <= watchdog + 1'b1;
                    end
                end

                REPORT: begin
                    watchdog <= 32'd0;
                    if (retired_valid && retired_ready)
                        state <= IDLE;
                end

                default: begin
                    failed <= 1'b1;
                    state <= IDLE;
                end
            endcase
        end
    end
endmodule

`default_nettype wire

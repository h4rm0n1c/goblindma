`timescale 1ns/1ps
`default_nettype none

// Fair, single-outstanding request mux for application clients. Requests are
// accepted only when the downstream health-managed service accepts them, so
// no hidden client-side queue can deadlock a retirement barrier. Responses
// remain owned by their requester until that client accepts them.
module ddr_application_client_mux #(
    parameter integer CLIENT_COUNT = 2,
    parameter integer PAGE_ADDR_WIDTH = 20
) (
    input  wire                                  clk,
    input  wire                                  reset_n,
    input  wire                                  retirement_barrier_active,

    input  wire [CLIENT_COUNT-1:0]               client_request_valid,
    output reg  [CLIENT_COUNT-1:0]               client_request_ready,
    input  wire [CLIENT_COUNT-1:0]               client_request_write,
    input  wire [CLIENT_COUNT*PAGE_ADDR_WIDTH-1:0] client_request_page,
    input  wire [CLIENT_COUNT*6-1:0]             client_request_word_in_page,
    input  wire [CLIENT_COUNT*512-1:0]           client_request_writedata,
    input  wire [CLIENT_COUNT*64-1:0]            client_request_byteenable,
    output reg  [CLIENT_COUNT-1:0]               client_response_valid,
    input  wire [CLIENT_COUNT-1:0]               client_response_ready,
    output reg  [CLIENT_COUNT*512-1:0]           client_response_readdata,
    output reg  [CLIENT_COUNT*4-1:0]             client_response_error,

    output reg                                   service_request_valid,
    input  wire                                  service_request_ready,
    output wire [((CLIENT_COUNT <= 1) ? 1 : $clog2(CLIENT_COUNT))-1:0]
                                                  service_request_client,
    output reg                                   service_request_write,
    output reg  [PAGE_ADDR_WIDTH-1:0]            service_request_page,
    output reg  [5:0]                            service_request_word_in_page,
    output reg  [511:0]                          service_request_writedata,
    output reg  [63:0]                           service_request_byteenable,
    input  wire                                  service_response_valid,
    output wire                                  service_response_ready,
    input  wire [511:0]                          service_response_readdata,
    input  wire [3:0]                            service_response_error,

    output wire                                  all_clients_drained
);
    localparam integer CLIENT_INDEX_WIDTH =
        (CLIENT_COUNT <= 1) ? 1 : $clog2(CLIENT_COUNT);

    reg active;
    reg [CLIENT_INDEX_WIDTH-1:0] owner;
    reg [CLIENT_INDEX_WIDTH-1:0] round_robin_start;
    reg found;
    reg [CLIENT_INDEX_WIDTH-1:0] selected;
    integer offset;
    integer candidate;

    always @* begin
        found = 1'b0;
        selected = round_robin_start;
        for (offset = 0; offset < CLIENT_COUNT; offset = offset + 1) begin
            candidate = integer'(round_robin_start) + offset;
            if (candidate >= CLIENT_COUNT)
                candidate = candidate - CLIENT_COUNT;
            if (!found && client_request_valid[candidate]) begin
                found = 1'b1;
                selected = CLIENT_INDEX_WIDTH'(candidate);
            end
        end

        client_request_ready = {CLIENT_COUNT{1'b0}};
        service_request_valid = 1'b0;
        service_request_write = 1'b0;
        service_request_page = {PAGE_ADDR_WIDTH{1'b0}};
        service_request_word_in_page = 6'b0;
        service_request_writedata = 512'b0;
        service_request_byteenable = 64'b0;

        client_response_valid = {CLIENT_COUNT{1'b0}};
        client_response_readdata = {CLIENT_COUNT*512{1'b0}};
        client_response_error = {CLIENT_COUNT*4{1'b0}};

        if (active) begin
            client_response_valid[owner] = service_response_valid;
            client_response_readdata[owner*512 +: 512] =
                service_response_readdata;
            client_response_error[owner*4 +: 4] = service_response_error;
        end else if (!retirement_barrier_active && found) begin
            service_request_valid = client_request_valid[selected];
            service_request_write = client_request_write[selected];
            service_request_page = client_request_page[
                selected*PAGE_ADDR_WIDTH +: PAGE_ADDR_WIDTH];
            service_request_word_in_page = client_request_word_in_page[
                selected*6 +: 6];
            service_request_writedata = client_request_writedata[
                selected*512 +: 512];
            service_request_byteenable = client_request_byteenable[
                selected*64 +: 64];
            client_request_ready[selected] = service_request_ready;
        end
    end

    assign service_response_ready = active && client_response_ready[owner];
    assign all_clients_drained = !active;
    assign service_request_client = active ? owner : selected;

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            active <= 1'b0;
            owner <= {CLIENT_INDEX_WIDTH{1'b0}};
            round_robin_start <= {CLIENT_INDEX_WIDTH{1'b0}};
        end else if (!active) begin
            if (service_request_valid && service_request_ready) begin
                active <= 1'b1;
                owner <= selected;
            end
        end else if (service_response_valid && service_response_ready) begin
            active <= 1'b0;
            if (owner == CLIENT_INDEX_WIDTH'(CLIENT_COUNT - 1))
                round_robin_start <= {CLIENT_INDEX_WIDTH{1'b0}};
            else
                round_robin_start <= owner + 1'b1;
        end
    end

endmodule

`default_nettype wire

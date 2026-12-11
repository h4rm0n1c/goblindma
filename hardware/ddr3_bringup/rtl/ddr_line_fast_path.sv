`timescale 1ns/1ps
`default_nettype none

// Pipelined, lease-checked line path into the shared DDR user port
// (AFI clock). See docs/DDR_LINE_FABRIC.md.
//
// Authority: a line request is accepted only when
//   - it carries lease_ok and its lease generation equals the memory
//     service's current admission generation. Admission checked owner,
//     allocation frontier and bad-page map for that page at that generation;
//     a retirement barrier, retire completion or map change moves the
//     generation (allocation only grants, so it does not);
//   - the service is qualified and its map is ready, no retirement barrier is
//     active, and the page is inside the device and below the frontier.
// Accepted lines go to the EMIF one per clock with many reads outstanding.
// Rejected writes are dropped and counted as failed; a rejected read gets a
// zero-data error response, in order, once older reads have returned.
//
// The guarded memory-service port (svc_*) keeps priority at the EMIF and its
// single read is routed back by a source tracker. A fatal ECC read on the
// fast path zeroes the data, reports error 4'hf and raises a runtime fault for
// that line's page; while any runtime fault is pending nothing new is issued.
// `drained` (no fast-path read outstanding at the EMIF and the command stage
// empty) joins the retirement barrier's drain condition.
//
// The mem_* port goes through ddr_emif_command_stage: commands reach the EMIF
// from registers, and the waitrequest seen here (c_wait) is a register, so no
// logic of ours shares a clock with the EMIF controller's combinational
// waitrequest or its command inputs.
module ddr_line_fast_path #(
    parameter integer PAGE_COUNT = 1_048_576,
    parameter integer PAGE_ADDR_WIDTH = 20,
    parameter integer TRACK_DEPTH_LOG2 = 9
) (
    input  wire                         clk,
    input  wire                         reset_n,

    input  wire                         startup_qualified,
    input  wire                         map_ready,
    input  wire                         retirement_barrier_active,
    input  wire [PAGE_ADDR_WIDTH:0]     allocated_page_limit,
    input  wire [31:0]                  generation_gray,

    input  wire                         req_valid,
    output wire                         req_ready,
    input  wire                         req_write,
    input  wire                         req_lease_ok,
    input  wire [31:0]                  req_generation_gray,
    input  wire [PAGE_ADDR_WIDTH-1:0]   req_page,
    input  wire [5:0]                   req_line,
    input  wire [511:0]                 req_writedata,
    input  wire [63:0]                  req_byteenable,
    output wire                         resp_valid,
    input  wire                         resp_ready,
    output wire [511:0]                 resp_readdata,
    output wire [3:0]                   resp_error,
    output wire                         write_complete,
    output wire                         write_error,
    output wire [3:0]                   write_error_code,

    input  wire                         svc_read,
    input  wire                         svc_write,
    input  wire [PAGE_ADDR_WIDTH+5:0]   svc_address,
    input  wire [511:0]                 svc_writedata,
    input  wire [63:0]                  svc_byteenable,
    output wire                         svc_waitrequest,
    output wire                         svc_readdatavalid,
    output wire [511:0]                 svc_readdata,
    output wire [3:0]                   svc_readdata_error,

    output wire                         mem_read,
    output wire                         mem_write,
    output wire [PAGE_ADDR_WIDTH+5:0]   mem_address,
    output wire [511:0]                 mem_writedata,
    output wire [63:0]                  mem_byteenable,
    input  wire                         mem_waitrequest,
    input  wire                         mem_readdatavalid,
    input  wire [511:0]                 mem_readdata,
    input  wire [3:0]                   mem_readdata_error,

    input  wire                         svc_fault_valid,
    output wire                         svc_fault_ready,
    input  wire [PAGE_ADDR_WIDTH-1:0]   svc_fault_page,
    output wire                         fault_valid,
    input  wire                         fault_ready,
    output wire [PAGE_ADDR_WIDTH-1:0]   fault_page,
    output wire                         fast_fault_pending,
    output wire                         drained
);
    localparam [3:0] ERROR_RANGE = 4'd2;
    localparam [3:0] ERROR_RETRY = 4'd3;
    localparam [3:0] ERROR_NOT_ALLOCATED = 4'd4;
    localparam [3:0] ERROR_LEASE = 4'd6;
    localparam [PAGE_ADDR_WIDTH:0] PAGE_COUNT_EXT = (PAGE_ADDR_WIDTH + 1)'(PAGE_COUNT);
    localparam integer TRACK_LIMIT = (1 << TRACK_DEPTH_LOG2) - 1;

    // ---------------- check stage (registered command) ----------------
    wire [PAGE_ADDR_WIDTH:0] page_ext = {1'b0, req_page};
    reg  [3:0] check_error;
    always @* begin
        check_error = 4'd0;
        if (!startup_qualified || !map_ready || retirement_barrier_active)
            check_error = ERROR_RETRY;
        else if (!req_lease_ok || req_generation_gray != generation_gray)
            check_error = ERROR_LEASE;
        else if (page_ext >= PAGE_COUNT_EXT)
            check_error = ERROR_RANGE;
        else if (page_ext >= allocated_page_limit)
            check_error = ERROR_NOT_ALLOCATED;
    end

    reg                        b_valid, b_write;
    reg  [3:0]                 b_error;
    reg  [PAGE_ADDR_WIDTH-1:0] b_page;
    reg  [5:0]                 b_line;
    reg  [511:0]               b_data;
    reg  [63:0]                b_be;

    reg                        fault_q;
    reg  [PAGE_ADDR_WIDTH-1:0] fault_page_q;
    wire any_fault = svc_fault_valid || fault_q;

    // Read source tracker: one entry per read accepted by the command stage
    // (the stage keeps order, so returns still match entries in order).
    wire trk_valid;
    wire trk_ready_unused;
    wire [PAGE_ADDR_WIDTH:0] trk_data;           // {fast, page}
    wire [TRACK_DEPTH_LOG2+1:0] trk_count;
    reg  [TRACK_DEPTH_LOG2+1:0] fast_out;        // fast reads at the EMIF
    // Room for one more tracked read, registered so the EMIF command does not
    // depend on a compare of the FIFO count (that path reached the EMIF
    // controller's combinational waitrequest; build IOBGSs, +0.128 ns). The
    // flag is one cycle old and at most one read is tracked per cycle, so one
    // less than the old bound keeps the same limit: count never exceeds
    // TRACK_LIMIT - 1.
    reg  trk_room;
    always @(posedge clk or negedge reset_n)
        if (!reset_n) trk_room <= 1'b0;
        else trk_room <= trk_count < (TRACK_DEPTH_LOG2+2)'(TRACK_LIMIT - 2);

    wire svc_req = svc_read || svc_write;
    wire live_ok = startup_qualified && map_ready && !retirement_barrier_active;
    wire b_reject = b_valid && (b_error != 4'd0 || !live_ok);
    wire [3:0] b_reject_code = b_error != 4'd0 ? b_error : ERROR_RETRY;
    // A rejected read waits for older fast reads so responses stay in order.
    wire reject_go = b_reject && (b_write || (fast_out == 0 && resp_ready));
    // Command stage port (c_*): Avalon, c_wait is a register (stage full).
    wire c_wait;
    wire stage_empty;
    // Avalon: a command presented while waitrequest is high is held, unchanged,
    // until accepted. fast_hold keeps the fast command (and the EMIF mux) in
    // place; the command is never conditioned on waitrequest, so there is no
    // combinational path from waitrequest back to read/write.
    reg  fast_hold;
    wire fast_cmd = fast_hold ||
                    (b_valid && !b_reject && !svc_req && !any_fault && (b_write || trk_room));
    wire issue_go = fast_cmd && !c_wait;
    wire b_consume = (!fast_hold && reject_go) || issue_go;
    assign req_ready = !b_valid || b_consume;
    wire load = req_valid && req_ready;

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            b_valid <= 1'b0; b_write <= 1'b0; b_error <= 4'd0;
            b_page <= {PAGE_ADDR_WIDTH{1'b0}}; b_line <= 6'd0;
            fast_hold <= 1'b0;
        end else begin
            fast_hold <= fast_cmd && c_wait;
            if (load) begin
                b_valid <= 1'b1; b_write <= req_write; b_error <= check_error;
                b_page <= req_page; b_line <= req_line;
            end else if (b_consume) begin
                b_valid <= 1'b0;
            end
        end
    end
    always @(posedge clk)
        if (load) begin b_data <= req_writedata; b_be <= req_byteenable; end

    // ---------------- command stage and EMIF port ----------------
    wire svc_sel = svc_req && !fast_hold;
    wire c_read = svc_sel ? svc_read : (fast_cmd && !b_write);
    wire c_write = svc_sel ? svc_write : (fast_cmd && b_write);
    wire [PAGE_ADDR_WIDTH+5:0] c_address = svc_sel ? svc_address : {b_page, b_line};
    wire [511:0] c_writedata = svc_sel ? svc_writedata : b_data;
    wire [63:0] c_byteenable = svc_sel ? svc_byteenable : b_be;
    assign svc_waitrequest = c_wait || fast_hold;
    wire svc_read_accepted = svc_sel && svc_read && !svc_write && !c_wait;

    ddr_emif_command_stage #(.ADDR_WIDTH(PAGE_ADDR_WIDTH + 6)) command_stage (
        .clk(clk), .reset_n(reset_n),
        .in_read(c_read), .in_write(c_write), .in_address(c_address),
        .in_writedata(c_writedata), .in_byteenable(c_byteenable),
        .in_waitrequest(c_wait),
        .out_read(mem_read), .out_write(mem_write), .out_address(mem_address),
        .out_writedata(mem_writedata), .out_byteenable(mem_byteenable),
        .out_waitrequest(mem_waitrequest),
        .empty(stage_empty));
    wire fast_read_accepted = issue_go && !b_write;

    sync_fifo #(.WIDTH(PAGE_ADDR_WIDTH + 1), .DEPTH_LOG2(TRACK_DEPTH_LOG2),
                .RAM_STYLE("M20K")) read_sources (
        .clk(clk), .reset_n(reset_n),
        .wr_valid(svc_read_accepted || fast_read_accepted), .wr_ready(trk_ready_unused),
        .wr_data(svc_read_accepted ? {1'b0, svc_address[PAGE_ADDR_WIDTH+5:6]} : {1'b1, b_page}),
        .rd_valid(trk_valid), .rd_ready(mem_readdatavalid), .rd_data(trk_data),
        .count(trk_count));

    wire head_fast = trk_data[PAGE_ADDR_WIDTH];
    wire fatal_ecc = mem_readdata_error == 4'hf;
    wire fast_rdv = mem_readdatavalid && head_fast;
    assign svc_readdatavalid = mem_readdatavalid && !head_fast;
    assign svc_readdata = mem_readdata;
    assign svc_readdata_error = mem_readdata_error;

    // ---------------- responses and completions ----------------
    wire reject_read = !fast_hold && reject_go && !b_write;
    assign resp_valid = fast_rdv || reject_read;
    assign resp_readdata = (fast_rdv && !fatal_ecc) ? mem_readdata : 512'd0;
    assign resp_error = fast_rdv ? mem_readdata_error : b_reject_code;
    assign write_complete = b_valid && b_write && b_consume;
    assign write_error = !fast_hold && reject_go && b_write;
    assign write_error_code = b_reject_code;

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            fast_out <= {(TRACK_DEPTH_LOG2+2){1'b0}};
            fault_q <= 1'b0;
            fault_page_q <= {PAGE_ADDR_WIDTH{1'b0}};
        end else begin
            fast_out <= fast_out + {{(TRACK_DEPTH_LOG2+1){1'b0}}, fast_read_accepted}
                        - {{(TRACK_DEPTH_LOG2+1){1'b0}}, fast_rdv};
            if (fault_q && fault_ready && !svc_fault_valid)
                fault_q <= 1'b0;
            if (fast_rdv && fatal_ecc && !fault_q) begin
                fault_q <= 1'b1;
                fault_page_q <= trk_data[PAGE_ADDR_WIDTH-1:0];
            end
        end
    end

    // Service faults first; the fast path's single slot second.
    assign fault_valid = any_fault;
    assign fault_page = svc_fault_valid ? svc_fault_page : fault_page_q;
    assign svc_fault_ready = fault_ready;
    assign fast_fault_pending = fault_q;
    // A held or staged command was admitted before any barrier began; it
    // counts as in flight.
    assign drained = fast_out == 0 && !fast_hold && stage_empty;

    // synthesis translate_off
    reg held_valid = 1'b0, held_read, held_write;
    reg [PAGE_ADDR_WIDTH+5:0] held_address;
    reg c_held_valid = 1'b0, c_held_read, c_held_write;
    reg [PAGE_ADDR_WIDTH+5:0] c_held_address;
    always @(posedge clk) begin
        held_valid <= reset_n && (mem_read || mem_write) && mem_waitrequest;
        held_read <= mem_read; held_write <= mem_write; held_address <= mem_address;
        c_held_valid <= reset_n && (c_read || c_write) && c_wait;
        c_held_read <= c_read; c_held_write <= c_write; c_held_address <= c_address;
    end
    always @(posedge clk) if (reset_n) begin
        if ((svc_read_accepted || fast_read_accepted) && !trk_ready_unused)
            $fatal(1, "ddr_line_fast_path: read source tracker overflow");
        if (mem_readdatavalid && !trk_valid)
            $fatal(1, "ddr_line_fast_path: read data without a tracked read");
        if (fast_rdv && !resp_ready)
            $fatal(1, "ddr_line_fast_path: response FIFO full (credit violation)");
        if (svc_read && svc_write)
            $fatal(1, "ddr_line_fast_path: service read and write together");
        if (held_valid && (mem_read != held_read || mem_write != held_write ||
                           mem_address != held_address))
            $fatal(1, "ddr_line_fast_path: EMIF command changed under waitrequest");
        if (c_held_valid && (c_read != c_held_read || c_write != c_held_write ||
                             c_address != c_held_address))
            $fatal(1, "ddr_line_fast_path: staged command changed under waitrequest");
    end
    // synthesis translate_on
endmodule

`default_nettype wire

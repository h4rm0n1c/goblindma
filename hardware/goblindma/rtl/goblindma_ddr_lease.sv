`timescale 1ns/1ps
`default_nettype none

// goblindma DDR line port -> DDR line fast path (docs/GOBLINDMA_PLATFORM.md).
//
// One clock: the goblindma engine runs on the EMIF AFI clock (200 MHz), so the line
// port reaches ddr_line_fast_path without a clock crossing.
//
// Authority stays with the memory service (docs/DDR_LINE_FABRIC.md):
//   - each line's page (ln_addr[25:6]) needs a lease: an admission answer
//     from ddr_multi_client_memory_service that the page belongs to the DMA
//     client, is allocated and is healthy, tagged with the admission
//     generation;
//   - ddr_line_fast_path accepts the line only if the lease is ok and its
//     generation is still current, and rejects it otherwise (error 6).
// This adapter fetches leases and must report them faithfully: the fast path
// trusts lease_ok, so a wrong ok would open a foreign page (the bench's
// "negative answer cached" mutation reaches a retired page). It caches one
// positive answer per stream, each with its generation. A stream is a
// requester and direction, {ln_role, ln_write}: DMA writes (H2C), DMA reads
// (C2H), role writes and role reads. The engine's arbiter interleaves them
// a few lines at a time and each is sequential, so one lookup serves a 4 KiB
// page of 64 lines per stream. A negative answer is never cached: the line
// is sent with lease_ok = 0, the fast path rejects it, and the next line asks
// again (allocation can grant a page without moving the generation).
//
// Lookahead (GoblinDMA 3 item B): once a stream reaches line PF_LINE of a
// page it holds, the adapter asks for the next page while the current one
// streams, so a sequential stream does not wait 6-7 cycles for a lookup at
// each page boundary. A positive answer waits in the stream's next slot and
// becomes its cached page when the first line of that page arrives; it obeys
// the cached-page rule (exact page, generation still current). The
// generation moves only on revocation (ddr_multi_client_memory_service), so
// an early positive answer carries no more trust than a cached one. A
// negative answer only stops the adapter asking again for that page; it is
// never used for a line. Demand lookups go first: a lookahead question is
// asked only when no line waits for one.
//
// Responses: the fast path never waits for response space, so reads are
// credited. At most 2^RESP_DEPTH_LOG2 reads are outstanding between
// acceptance from goblindma and goblindma taking the response, and the response FIFO
// holds that many.
//
// Writes: the fast path reports every write once, write_complete with
// write_error set on failure. goblindma wants exactly one of ln_wdone / ln_werr.
//
// Flush: `flush` is the goblindma engine's reset (a PCIe reset, or the BAR2 engine
// reset). Lines already given to the fast path still complete there, and
// their responses and write reports must not reach the next engine session
// as its own. While flushing, and afterwards until every issued read has
// returned and every issued write has been reported, the adapter accepts
// nothing, drops lines not yet issued, discards responses and suppresses
// write reports. The adapter itself is reset with the fast path (AFI reset)
// and accepts no line while that reset is held.
module goblindma_ddr_lease #(
    parameter integer RESP_DEPTH_LOG2 = 8,
    parameter integer PF_LINE = 16        // line of a page that starts the next page's lookup
) (
    input wire ln_role,
    output reg role_refused,
    input  wire          clk,
    input  wire          reset_n,
    input  wire          flush,            // goblindma engine in reset
    // goblindma line port
    input  wire          ln_valid,
    output wire          ln_ready,
    input  wire          ln_write,
    input  wire [25:0]   ln_addr,          // 64-byte line address
    input  wire [511:0]  ln_wdata,
    input  wire [63:0]   ln_be,
    output wire          ln_rvalid,
    input  wire          ln_rready,
    output wire [511:0]  ln_rdata,
    output wire [3:0]    ln_rerr,
    output wire          ln_wdone,
    output wire          ln_werr,
    // ddr_line_fast_path request side
    output wire          req_valid,
    input  wire          req_ready,
    output wire          req_write,
    output wire          req_lease_ok,
    output wire [31:0]   req_generation_gray,
    output wire [19:0]   req_page,
    output wire [5:0]    req_line,
    output wire [511:0]  req_writedata,
    output wire [63:0]   req_byteenable,
    input  wire          resp_valid,
    output wire          resp_ready,
    input  wire [511:0]  resp_readdata,
    input  wire [3:0]    resp_error,
    input  wire          write_complete,
    input  wire          write_error,
    // memory-service admission
    output reg           adm_valid,
    input  wire          adm_ready,
    output wire [19:0]   adm_page,
    output reg  [15:0]   adm_id,
    input  wire          adm_resp_valid,
    input  wire [15:0]   adm_resp_id,
    input  wire          adm_resp_ok,
    input  wire [31:0]   adm_resp_generation_gray,
    input  wire [31:0]   generation_gray,  // current admission generation
    // status
    output reg  [15:0]   lookups,          // demand admission queries (a line waited)
    output reg  [15:0]   refusals,         // negative demand answers
    output reg  [15:0]   prefetches,       // lookahead admission queries
    output reg           draining
);
    localparam integer CREDITS = 1 << RESP_DEPTH_LOG2;

    // ---------------- stage A: one accepted line ----------------
    reg a_role;
    reg          a_valid, a_write, a_hit;
    reg  [25:0]  a_addr;
    reg  [31:0]  a_hgen;               // generation of the cached answer a hit used
    reg  [511:0] a_data;
    reg  [63:0]  a_be;
    // demand lease answer for the line in stage A
    reg          asked, ans_valid, ans_ok;
    reg  [31:0]  ans_gen;
    // per stream (index {role, write}): cached page and lookahead slot
    reg  [3:0]   cache_valid;
    reg  [19:0]  cache_page [0:3];
    reg  [31:0]  cache_gen [0:3];
    reg  [3:0]   nxt_valid;            // positive lookahead answer held
    reg  [3:0]   nxt_tried;            // lookahead for nxt_page asked or answered
    reg  [19:0]  nxt_page [0:3];
    reg  [31:0]  nxt_gen [0:3];
    // lookahead question in flight
    reg          pf_asked;
    reg  [1:0]   pf_s;
    reg  [15:0]  pf_id;
    reg  [19:0]  pf_page;
    // lookahead request, registered from the last line loaded
    reg          pf_want;
    reg  [1:0]   pf_want_s;
    reg  [19:0]  pf_want_page;
    // output stage: two entries, registered occupancy
    reg  [1:0]   o_count;
    reg  [RESP_DEPTH_LOG2:0] rd_out;   // reads accepted, response not yet taken

    wire a_lease = a_hit || ans_valid;
    wire a_go = a_valid && a_lease && o_count != 2'd2 && !draining;
    wire credit_ok = rd_out != CREDITS[RESP_DEPTH_LOG2:0];
    // alive: nothing is accepted while the adapter (with the fast path) is
    // held in reset, e.g. before EMIF calibration; a line taken then would be
    // lost and never answered.
    reg alive;
    always @(posedge clk or negedge reset_n)
        if (!reset_n) alive <= 1'b0;
        else alive <= 1'b1;
    assign ln_ready = alive && !draining && !flush && (!a_valid || a_go) && (ln_write || credit_ok);
    wire load = ln_valid && ln_ready;

    // The answer for stage A updates the cache on a_go; a line loading in the
    // same cycle sees it through this bypass.
    wire [1:0] a_s = {a_role, a_write};
    wire [1:0] ln_s = {ln_role, ln_write};
    wire fill = a_go && ans_valid && ans_ok;
    wire [19:0] ln_page = ln_addr[25:6];
    wire cur_hit = cache_valid[ln_s] && cache_page[ln_s] == ln_page &&
                   cache_gen[ln_s] == generation_gray;
    wire nxt_hit = nxt_valid[ln_s] && nxt_page[ln_s] == ln_page &&
                   nxt_gen[ln_s] == generation_gray;
    wire byp_hit = fill && a_s == ln_s && a_addr[25:6] == ln_page && ans_gen == generation_gray;
    wire hit_now = cur_hit || nxt_hit || byp_hit;
    // Promote the lookahead answer when its page starts (and the cached page
    // or the bypass did not already cover the line).
    wire promote = load && nxt_hit && !cur_hit && !byp_hit;

    reg adm_is_pf;                     // the question in adm_valid is a lookahead
    reg [15:0] demand_id;
    wire demand_ask = a_valid && !a_hit && !asked && !adm_valid && !draining;
    wire pf_ask = pf_want && !demand_ask && !(a_valid && !a_hit && !asked) &&
                  !asked && !pf_asked && !adm_valid && !draining;
    assign adm_page = adm_is_pf ? pf_page : a_addr[25:6];
    reg refusal_pending;
    wire demand_answer = adm_resp_valid && asked && !(adm_valid && !adm_is_pf) && !ans_valid &&
                         adm_resp_id == demand_id && a_valid && !a_go;
    wire pf_answer = adm_resp_valid && pf_asked && !(adm_valid && adm_is_pf) && adm_resp_id == pf_id;
    integer i;

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            a_valid <= 1'b0; a_write <= 1'b0; a_role <= 1'b0; a_hit <= 1'b0; a_addr <= 26'd0;
            a_hgen <= 32'd0;
            asked <= 1'b0; ans_valid <= 1'b0; ans_ok <= 1'b0; ans_gen <= 32'd0;
            adm_valid <= 1'b0; adm_id <= 16'd0; adm_is_pf <= 1'b0; demand_id <= 16'd0;
            cache_valid <= 4'd0; nxt_valid <= 4'd0; nxt_tried <= 4'd0;
            for (i = 0; i < 4; i = i + 1) begin
                cache_page[i] <= 20'd0; cache_gen[i] <= 32'd0;
                nxt_page[i] <= 20'd0; nxt_gen[i] <= 32'd0;
            end
            pf_asked <= 1'b0; pf_s <= 2'd0; pf_id <= 16'd0; pf_page <= 20'd0;
            pf_want <= 1'b0; pf_want_s <= 2'd0; pf_want_page <= 20'd0;
            lookups <= 16'd0; refusals <= 16'd0; prefetches <= 16'd0; refusal_pending <= 1'b0;
        end else begin
            refusal_pending <= demand_answer && !adm_resp_ok;
            if (refusal_pending) refusals <= refusals + 16'd1;
            if (fill) begin
                cache_valid[a_s] <= 1'b1;
                cache_page[a_s] <= a_addr[25:6]; cache_gen[a_s] <= ans_gen;
            end else if (a_go && ans_valid) begin
                cache_valid[a_s] <= 1'b0;
            end
            if (promote) begin
                cache_valid[ln_s] <= 1'b1;
                cache_page[ln_s] <= nxt_page[ln_s]; cache_gen[ln_s] <= nxt_gen[ln_s];
                nxt_valid[ln_s] <= 1'b0;
            end
            if (a_go) begin
                a_valid <= 1'b0; asked <= 1'b0; ans_valid <= 1'b0;
            end
            if (load) begin
                a_valid <= 1'b1; a_write <= ln_write; a_addr <= ln_addr; a_hit <= hit_now;
                a_role <= ln_role; a_hgen <= generation_gray;
            end
            // Lookahead want: a line of a page this stream holds, at or past
            // PF_LINE, whose next page is neither held nor already asked for.
            pf_want <= load && hit_now && ln_addr[5:0] >= PF_LINE[5:0] &&
                       !(nxt_tried[ln_s] && nxt_page[ln_s] == ln_page + 20'd1) &&
                       !(pf_asked && pf_s == ln_s && pf_page == ln_page + 20'd1);
            pf_want_s <= ln_s; pf_want_page <= ln_page + 20'd1;
            // Ask once per missing line; the id names the question so a
            // stale answer can never be taken for it.
            if (demand_ask) begin
                adm_valid <= 1'b1; adm_id <= adm_id + 16'd1; demand_id <= adm_id + 16'd1;
                adm_is_pf <= 1'b0; asked <= 1'b1;
                lookups <= lookups + 16'd1;
            end else if (pf_ask) begin
                adm_valid <= 1'b1; adm_id <= adm_id + 16'd1; pf_id <= adm_id + 16'd1;
                adm_is_pf <= 1'b1; pf_asked <= 1'b1; pf_s <= pf_want_s; pf_page <= pf_want_page;
                nxt_tried[pf_want_s] <= 1'b1; nxt_valid[pf_want_s] <= 1'b0;
                nxt_page[pf_want_s] <= pf_want_page;
                prefetches <= prefetches + 16'd1;
            end else if (adm_valid && adm_ready) begin
                adm_valid <= 1'b0;
            end
            if (demand_answer) begin
                ans_valid <= 1'b1; ans_ok <= adm_resp_ok; ans_gen <= adm_resp_generation_gray;
            end
            if (pf_answer) begin
                pf_asked <= 1'b0;
                if (adm_resp_ok && nxt_tried[pf_s] && nxt_page[pf_s] == pf_page) begin
                    nxt_valid[pf_s] <= 1'b1; nxt_gen[pf_s] <= adm_resp_generation_gray;
                end
            end
            if (draining) begin
                a_valid <= 1'b0; asked <= 1'b0; ans_valid <= 1'b0;
                cache_valid <= 4'd0; nxt_valid <= 4'd0; nxt_tried <= 4'd0;
                pf_asked <= 1'b0; pf_want <= 1'b0;
            end
        end
    end
    always @(posedge clk)
        if (load) begin a_data <= ln_wdata; a_be <= ln_be; end

    // Carry the requesting lane only as far as admission; all pages still
    // use the existing DMA authority. Count a refused line, including writes,
    // independently of later fast-path errors and flush/discard delivery.
    always @(posedge clk or negedge reset_n)
        if (!reset_n) role_refused <= 1'b0;
        else role_refused <= a_go && a_role && !a_hit && !ans_ok;

    // ---------------- output stage (two entries) ----------------
    localparam integer OW = 1 + 1 + 32 + 26 + 512 + 64;
    reg  [OW-1:0] o_q0, o_q1;
    wire [OW-1:0] a_word = {a_write, a_hit ? 1'b1 : ans_ok, a_hit ? a_hgen : ans_gen,
                            a_addr, a_data, a_be};
    wire pop = o_count != 2'd0 && req_ready;
    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) o_count <= 2'd0;
        else if (draining) o_count <= 2'd0;
        else o_count <= o_count + {1'b0, a_go} - {1'b0, pop};
    end
    always @(posedge clk) begin
        if (pop) o_q0 <= o_q1;
        if (a_go) begin
            if (o_count == 2'd0 || (o_count == 2'd1 && pop)) o_q0 <= a_word;
            else o_q1 <= a_word;
        end
    end
    assign req_valid = o_count != 2'd0;
    assign {req_write, req_lease_ok, req_generation_gray} = o_q0[OW-1 -: 34];
    assign req_page = o_q0[OW-35 -: 20];
    assign req_line = o_q0[OW-55 -: 6];
    assign req_writedata = o_q0[575:64];
    assign req_byteenable = o_q0[63:0];

    // ---------------- responses ----------------
    wire fifo_wr_ready;
    wire [RESP_DEPTH_LOG2+1:0] fifo_count;
    wire fifo_rvalid;
    sync_fifo #(.WIDTH(516), .DEPTH_LOG2(RESP_DEPTH_LOG2), .RAM_STYLE("M20K")) responses (
        .clk(clk), .reset_n(reset_n),
        .wr_valid(resp_valid), .wr_ready(fifo_wr_ready),
        .wr_data({resp_error, resp_readdata}),
        .rd_valid(fifo_rvalid), .rd_ready((ln_rready && !flush) || draining), .rd_data({ln_rerr, ln_rdata}),
        .count(fifo_count));
    assign resp_ready = fifo_wr_ready;
    wire quiet = draining || flush;
    assign ln_rvalid = fifo_rvalid && !quiet;

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) rd_out <= {(RESP_DEPTH_LOG2+1){1'b0}};
        else if (draining) rd_out <= {(RESP_DEPTH_LOG2+1){1'b0}};
        else rd_out <= rd_out + {{RESP_DEPTH_LOG2{1'b0}}, load && !ln_write}
                              - {{RESP_DEPTH_LOG2{1'b0}}, ln_rvalid && ln_rready};
    end

    // Lines issued to the fast path and not yet answered (reads) or reported
    // (writes). Neither is reset by a flush: they describe the fast path.
    reg [RESP_DEPTH_LOG2+1:0] down_reads;
    reg [9:0] down_writes;
    wire issue = req_valid && req_ready;
    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            down_reads <= {(RESP_DEPTH_LOG2+2){1'b0}}; down_writes <= 10'd0; draining <= 1'b0;
        end else begin
            down_reads <= down_reads + {{(RESP_DEPTH_LOG2+1){1'b0}}, issue && !req_write}
                                     - {{(RESP_DEPTH_LOG2+1){1'b0}}, resp_valid};
            down_writes <= down_writes + {9'd0, issue && req_write} - {9'd0, write_complete};
            if (flush) draining <= 1'b1;
            else if (draining && down_reads == 0 && down_writes == 10'd0 &&
                     !(issue || resp_valid || write_complete) && fifo_count == 0 &&
                     !fifo_rvalid && o_count == 2'd0 && !a_valid && !adm_valid)
                draining <= 1'b0;
        end
    end

    assign ln_wdone = write_complete && !write_error && !quiet;
    assign ln_werr = write_complete && write_error && !quiet;

    // synthesis translate_off
    /* verilator lint_off SYNCASYNCNET */
    always @(posedge clk) if (reset_n) begin
        if (resp_valid && !fifo_wr_ready)
            $fatal(1, "goblindma_ddr_lease: response FIFO overflow (credit violation)");
        if (write_error && !write_complete)
            $fatal(1, "goblindma_ddr_lease: write_error without write_complete");
    end
    /* verilator lint_on SYNCASYNCNET */
    // synthesis translate_on
endmodule

`default_nettype wire

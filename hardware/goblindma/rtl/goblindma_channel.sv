`default_nettype none
`timescale 1ns/1ps
// One DMA channel of the video DMA engine (200 MHz). C2H = 0: host to card
// DDR (frames). C2H = 1: card DDR to host (bitstream).
// docs/GOBLINDMA_SPEC.md sections 3-5 and 8, review F3, F4, F7, F8, F14;
// docs/GOBLINDMA_ENGINE.md.
//
// NVMe-style rings in host memory. One descriptor at a time:
//   IDLE   wait for SQ entries (sq_head != sq_tail) and a free CQ slot
//          (F14: the slot is reserved before the descriptor starts)
//   FETCH  read the 32 B descriptor through the shared tag pool
//   CHECK  validate: 4 KiB-aligned host and card addresses, card address
//          below 4 GiB, length 256 B multiple in (0, 64 MiB], flags bit 0
//          only, reserved zero, no wrap of host + length
//   DATA   move the data (below)
//   CQ     post the 16 B completion entry; an error also stops the channel
//   STOP   stopped after an error until reset_req
//
// H2C data: MRd of read_rows rows (min(MRRS, 512 B)) at host + offset; tags
// complete in any order and are released to DDR in request order, two rows
// per 64 B line. The CQ entry goes out only after DDR acknowledged every line
// (F8 for H2C).
// C2H data: 64 B line reads from DDR fill a staging FIFO; posted packets of
// packet_rows rows (min(MPS, 256 B)) leave when their rows are staged. The CQ
// entry follows the last data packet through the same posted arbiter (F8).
//
// Errors: a descriptor error (1), a completion error (2: UR, CA, poisoned,
// malformed or out of order), a timeout (3), a DDR error (4) or starvation
// (5: quarantined tags hold every tag or all completion space) stops issuing.
// The channel drains what it has outstanding (tags the pool takes away are
// "gone"), posts one CQ entry with the status and stops until a reset.
//
// v1.5 lifecycle (docs/GOBLINDMA_CTRL.md, "v1.5 register and reset contract"):
//   RESET  a 0->1 edge of reset_req or eng_req aborts: nothing new starts,
//          everything outstanding drains as for an error, no CQ entry is
//          posted for the aborted descriptor (one already being written
//          finishes); then the ring pointers, ERROR and a soft fault clear and
//          reset_gen counts. While reset_req is held the channel stays idle.
//   FAULT  soft (1 bad configuration, 2 SQ_TAIL outside the ring, 3 CQ_HEAD
//          outside the ring or past CQ_TAIL): stop and drain like an abort,
//          then wait for a reset; no CQ entry, the rings may be what is wrong.
//          hard (4 DDR watchdog, 5 posted-write watchdog): freeze; a reset is
//          never acknowledged, only a link-level reset (rst_n) recovers.
// Phase C prefetch (pf_en, docs/GOBLINDMA_PHASE_C_DESIGN.md): a fetcher
// reads up to 8 published SQ entries ahead into a queue, one read request per
// batch (no 4 KiB or ring-end crossing, at most read_rows), after reserving
// a CQ slot for each. IDLE then takes the queue head (QPOP) instead of
// fetching. A fetch error or starvation becomes an error entry at its place
// in the queue and stops further fetching. The fetcher shares the read
// request and reorder-RAM ports with the H2C mover, which keeps priority.
// The stop record ({fetched, issued, retired} SQ indices) is written when the
// channel stops (error, reset, fault), survives the reset and is cleared when
// the channel is next enabled; [retired, issued) had started moving data.
// Phase C overlap (H2C with prefetch, docs/GOBLINDMA_PHASE_C_DESIGN.md 3.3):
// issue, release and retirement are separate. A table of 4 descriptors
// (3-bit sequence numbers) holds what release and the CQ need. The FSM
// returns to IDLE once a descriptor's reads are all issued (r_seq: release
// to DDR; a_seq: DDR acknowledgements, in issue order; p_seq: the next CQ
// entry). An error belongs to the earliest descriptor it hits: release
// keeps writing the descriptors before it, drops it and everything after,
// the good ones before it get their CQ entries, then the error entry is
// posted after a full drain (S_DRAIN) and the channel stops. A reset or
// fault drops everything, drains and posts nothing new.
// Phase C sequencer input (C3, docs/GOBLINDMA_PHASE_C_DESIGN.md section 5):
// goblindma_seq_in offers grant-checked descriptors in a one-entry slot. IDLE
// alternates between the host queue (or ring) and the slot at descriptor
// boundaries. A sequencer descriptor runs like a host one but completes to
// the sink (rc_*) instead of the CQ, takes no CQ slot and never moves
// SQ_HEAD; with overlap each table entry carries its source (t_src). An error
// in a sequencer descriptor stops the channel like any error (ERROR, the stop
// record with its source bit), without a CQ entry or MSI. A channel reset
// flushes goblindma_seq_in, which aborts every accepted sequencer descriptor
// not yet retired; the reset is acknowledged only after that.
// A tag that the pool reports gone with gone_final (the read ended with UR
// or CA) is returned with free_valid like a completed tag; any other gone
// tag stays with the pool (quarantined).
module goblindma_channel #(
    parameter bit     C2H = 1'b0,
    parameter integer STAGE_LOG2 = 9,        // C2H staging FIFO rows (log2)
    parameter integer MSI_VECTORS = 4,
    parameter integer DDR_WD_TICKS = 2048,   // x 5.12 us: ~10.5 ms
    parameter integer POST_WD_TICKS = 9766   // ~50 ms, counted with bus mastering on
) (
    input  wire          clk,
    input  wire          rst_n,
    // configuration (changes only while the channel is disabled and idle)
    input  wire          enable,
    input  wire          reset_req,
    input  wire          eng_req,           // engine reset request (level)
    input  wire          tick,              // one cycle every 2^TICK_LOG2 cycles, free running
    input  wire          bme,
    input  wire          post_wait,         // engine: this channel's posted packet is waiting or stuck
    input  wire [63:0]   sq_base,
    input  wire [3:0]    sq_log2,           // SQ entries = 2^sq_log2 (1..15)
    input  wire [63:0]   cq_base,
    input  wire [3:0]    cq_log2,
    input  wire          msi_en,
    input  wire [4:0]    msi_vec,
    input  wire [15:0]   sq_tail,           // doorbells, latest value
    input  wire [15:0]   cq_head,
    input  wire [4:0]    read_rows,         // 4, 8 or 16
    input  wire [4:0]    packet_rows,       // 4 or 8
    input  wire          pf_en,             // Phase C prefetch (changes only while disabled)
    // Phase C status: cursors, queue and the stop record
    output reg  [15:0]   fetch_idx,
    output reg  [15:0]   issue_idx,         // registered: a diagnostic, kept off the status mirror's compare
    output reg  [3:0]    q_count,
    output reg  [59:0]   stop_rec,          // {fetched, issued, retired, status, gen, valid}
    output reg           stop_src,          // the stop was an error in a sequencer descriptor
    // Phase C sequencer input (goblindma_seq_in)
    output wire          seq_open,          // new sequencer work may be accepted
    output wire          seq_flush,         // reset: abort every accepted sequencer descriptor
    input  wire          seq_flushed,
    input  wire          seq_busy,
    input  wire          sl_valid,
    input  wire [255:0]  sl_desc,
    output reg           sl_take,
    output reg           rc_valid,
    output reg  [2:0]    rc_status,
    output reg  [26:0]   rc_bytes,
    // status
    output reg           idle,
    output reg  [2:0]    err_code,
    output reg  [15:0]   err_cookie,
    output reg  [15:0]   sq_head,
    output reg  [15:0]   cq_tail,
    output reg  [5:0]    owned,
    output reg  [3:0]    reset_gen,
    output wire [24:0]   fault,             // {cookie, hard, state, code}
    output wire          resetting,         // a reset is requested and not yet done
    output wire          active,            // moving data (statistics)
    output wire          quiet,             // in reset: offers no posted packet
    input  wire          posted_done,       // every posted packet accepted before quiet is on tx_st
    // read requests to the tag pool
    output reg           rq_valid,
    input  wire          rq_grant,
    output reg  [63:0]   rq_addr,
    output reg  [4:0]    rq_rows,
    input  wire [4:0]    rq_tag,
    input  wire          done_valid,
    input  wire [4:0]    done_tag,
    input  wire          gone_valid,
    input  wire [4:0]    gone_tag,
    input  wire [2:0]    gone_code,
    input  wire          gone_final,        // the read ended (UR/CA): free the tag
    output reg           free_valid,
    output reg  [4:0]    free_tag,
    input  wire          starved,           // the pool can never admit rq (engine)
    // reorder RAM
    output reg           rr_req,
    input  wire          rr_gnt,
    output reg  [8:0]    rr_addr,
    input  wire          rr_dvalid,
    input  wire [255:0]  rr_data,
    // posted packets
    output reg           pp_valid,
    input  wire          pp_grant,
    output reg  [63:0]   pp_addr,
    output reg  [4:0]    pp_rows,
    output reg           pp_half,
    output reg           pp_msi,
    output wire [4:0]    pp_msi_num,
    output reg  [127:0]  pp_cq,
    output wire          pr_valid,
    input  wire          pr_pop,
    output wire [255:0]  pr_row,
    // DDR line port (64 B lines, card byte address [31:6])
    output reg           ln_valid,
    input  wire          ln_ready,
    output wire          ln_write,
    output reg  [25:0]   ln_addr,
    output reg  [511:0]  ln_wdata,
    input  wire          ln_rvalid,
    output wire          ln_rready,
    input  wire [511:0]  ln_rdata,
    input  wire [3:0]    ln_rerr,
    input  wire          ln_wdone,
    input  wire          ln_werr
);
    localparam [3:0] S_IDLE = 4'd0, S_FETCH = 4'd1, S_FWAIT = 4'd2, S_FREAD = 4'd3,
                     S_FDATA = 4'd4, S_CHECK = 4'd5, S_DATA = 4'd6, S_CQ = 4'd7, S_STOP = 4'd8,
                     S_RESET = 4'd9, S_FAULT = 4'd10, S_QPOP = 4'd11, S_DRAIN = 4'd12;
    localparam [2:0] ST_DESC = 3'd1, ST_DDR = 3'd4, ST_STARVED = 3'd5,
                     ST_ABORT = 3'd6;          // internal: drain for a reset or fault, never posted
    localparam [3:0] F_CONFIG = 4'd1, F_SQ_TAIL = 4'd2, F_CQ_HEAD = 4'd3,
                     F_DDR_WD = 4'd4, F_POST_WD = 4'd5;

    assign ln_write = !C2H;
    assign pp_msi_num = msi_vec;

    reg [3:0] state;
    reg phase;
    reg [4:0] ftag;
    reg [255:0] desc;
    reg [63:0] host;
    reg [31:0] card;
    reg [21:0] len_rows;          // descriptor length in 32 B rows (<= 2^21)
    reg [15:0] cookie;
    reg irq;
    reg [21:0] issued_rows;       // H2C: rows requested; C2H: lines read x 2
    reg [21:0] done_rows;         // H2C: rows written to DDR; C2H: rows posted
    reg [2:0] status;             // first error of this descriptor
    reg src;                      // the current descriptor came from the sequencer
    reg pick_seq;                 // round robin: the last descriptor taken was the sequencer's
    reg err_src;                  // the error that stopped the channel was a sequencer descriptor's

    // Ring sizes are programmed only while disabled and idle. The local
    // copies add one cycle to the already mirrored configuration. The masks
    // are decoded into registers in that same cycle (fit XviicG: the decode
    // after sq_log2_q was the last group under +0.3 ns, into soft_pend).
    reg [3:0] sq_log2_q, cq_log2_q;
    reg [15:0] sq_mask, cq_mask;
    always @(posedge clk) begin
        sq_log2_q <= sq_log2; cq_log2_q <= cq_log2;
        sq_mask <= (16'd1 << sq_log2) - 16'd1;
        cq_mask <= (16'd1 << cq_log2) - 16'd1;
    end

    // ------------------------------------------------------------ lifecycle
    reg rr_q, er_q;               // reset_req / eng_req last cycle (edges)
    reg abort_pend;               // a reset is requested and not yet done
    reg soft_pend;                // a soft fault is draining
    reg [3:0] f_code, f_state;
    reg f_hard;
    reg [15:0] f_cookie;
    assign fault = {f_cookie, f_hard, f_state, f_code};
    assign resetting = abort_pend;
    wire stopping = abort_pend || soft_pend;
    wire [3:0] exit_state = abort_pend ? S_RESET : S_FAULT;

    // Configuration is checked while enabled (the register block takes
    // configuration writes only while the channel is disabled and idle).
    wire cfg_ok = sq_log2_q != 4'd0 && cq_log2_q != 4'd0 && sq_base[11:0] == 12'd0
                  && cq_base[11:0] == 12'd0 && (!msi_en || {27'd0, msi_vec} < MSI_VECTORS);
    // Doorbells. CQ_HEAD may only move forward over entries already written:
    // from the last accepted head, no further than CQ_TAIL.
    reg [15:0] cq_head_v;         // last accepted CQ_HEAD
    wire sq_bad = (sq_tail & ~sq_mask) != 16'd0;
    wire [15:0] cq_adv = (cq_head - cq_head_v) & cq_mask;
    wire [15:0] cq_out = (cq_tail - cq_head_v) & cq_mask;
    wire cq_bad = (cq_head & ~cq_mask) != 16'd0 || cq_adv > cq_out;
    // Not while a reset is requested: the request zeroes the doorbells in
    // the same mirrored word, a cycle before abort_pend is set.
    wire watch = enable && cfg_ok && !stopping && !reset_req && !eng_req
                 && state != S_FAULT && state != S_RESET;
    wire sq_avail = sq_head != sq_tail && !sq_bad;
    // a host descriptor can start: the prefetch queue head, or a published
    // SQ entry with a free CQ slot
    // A mirrored configuration/enable update may arrive in one word. Give
    // the prepared non-prefetch address one clock to follow the new base.
    wire host_rdy = pf_en ? q_count_now != 4'd0 : en_q && sq_avail && cq_space;
    wire cq_space = ((cq_tail + 16'd1) & cq_mask) != cq_head_v;

    // ------------------------------------------------------------ descriptor check
    wire [63:0] d_host = desc[63:0];
    wire [63:0] d_card = desc[127:64];
    wire [31:0] d_len = desc[159:128];
    wire [15:0] d_flags = desc[175:160];
    wire [15:0] d_cookie = desc[191:176];
    wire [64:0] d_end = {1'b0, d_host} + {33'd0, d_len};
    // Card range [card, card + len) must stay below 4 GiB (review I1): the
    // 33-bit end may equal 2^32 exactly, never more.
    wire [32:0] d_card_end = {1'b0, d_card[31:0]} + {1'b0, d_len};
    wire d_ok = d_host[11:0] == 12'd0 && d_card[11:0] == 12'd0 && d_card[63:32] == 32'd0
                && d_len != 32'd0 && d_len[7:0] == 8'd0
                && (d_len[31:26] == 6'd0 || d_len == 32'h0400_0000)
                && d_flags[15:1] == 15'd0 && desc[255:192] == 64'd0 && !d_end[64]
                && !(d_card_end[32] && d_card_end[31:0] != 32'd0);

    // ------------------------------------------------------------ H2C state
    // Order FIFO of issued data tags (request order), 32 x {tag, rows}.
    reg [9:0] ofifo [0:31];
    reg [5:0] o_wr, o_rd;
    wire o_empty = o_wr == o_rd;
    wire o_full = o_wr == {~o_rd[5], o_rd[4:0]};
    // Head and next entry kept in registers: o_h0 == ofifo[o_rd] and
    // o_h1 == ofifo[o_rd + 1] whenever those entries are valid. Reading the
    // head through the 32-entry array put its mux in front of done_bm[o_tag],
    // h2c_pop and rr_addr: 9-10 levels, -0.146 ns at 200 MHz in PR base fit
    // mQHiH0. The registers are loaded from a read at o_rd + 2 (registered
    // address only) or the entry being written, with h2c_pop as the last mux.
    reg [9:0] o_h0, o_h1;
    wire [4:0] o_tag = o_h0[9:5];
    wire [4:0] o_rows = o_h0[4:0];
    reg [31:0] done_bm, gone_bm;
    reg [31:0] final_bm;          // gone tags whose read ended (UR/CA): free on pop
    reg [4:0] rel_row;            // next row of the head tag to request from RAM
    reg [4:0] rel_got;            // rows of the head tag received
    reg [1:0] lines_res;          // lines with RAM reads issued, not yet accepted by DDR
    reg [255:0] asm_lo;
    reg asm_half, asm_full;
    reg [511:0] asm_line;
    reg [15:0] wr_out;            // DDR writes issued, not yet acknowledged

    // ------------------------------------------------------------ C2H state
    wire st_wr_ready;
    wire [STAGE_LOG2+1:0] st_count;
    reg st_wr_valid;
    reg [255:0] st_wr_data;
    reg [511:0] hold;
    reg hold_full, hold_half;
    reg [15:0] rd_out;            // DDR line reads outstanding
    reg [5:0] rows_res;           // rows of granted packets not yet popped
    reg st_drop;                  // error drain: pop staging locally
    wire st_pop = C2H ? (pr_pop || (st_drop && pr_valid)) : 1'b0;
    generate
        if (C2H) begin : g_stage
            sync_fifo #(.WIDTH(256), .DEPTH_LOG2(STAGE_LOG2), .RAM_STYLE("M20K"), .REGISTER_FULL(1'b1)) stage (
                .clk(clk), .reset_n(rst_n),
                .wr_valid(st_wr_valid), .wr_ready(st_wr_ready), .wr_data(st_wr_data),
                .rd_valid(pr_valid), .rd_ready(st_pop), .rd_data(pr_row), .count(st_count));
        end else begin : g_nostage
            assign st_wr_ready = 1'b0;
            assign st_count = {(STAGE_LOG2+2){1'b0}};
            assign pr_valid = 1'b0;
            assign pr_row = 256'd0;
        end
    endgenerate
    // Staging space is reserved before each line read (c2h_room), so the
    // FIFO cannot fill while the hold drains; st_wr_ready is a backstop.
    wire hold_take = hold_full && st_wr_ready && state == S_DATA;
    assign ln_rready = C2H && (!hold_full || (hold_take && hold_half));

    // Next request sizes.
    // Predict the counters as they will stand after this edge. A descriptor
    // check installs a new length and resets both C2H cursors at the edge.
    wire [21:0] size_len = state == S_CHECK ? d_len[26:5] : len_rows;
    wire [21:0] size_issued = state == S_CHECK ? 22'd0 :
        !C2H && mover && rq_valid && rq_grant && !rq_f ? issued_rows + {17'd0, rq_rows} :
        C2H && mover && ln_valid && ln_ready ? issued_rows + 22'd2 : issued_rows;
    wire [21:0] size_done = state == S_CHECK && !ov ? 22'd0 :
        C2H && mover && pp_valid && pp_grant ? done_rows + {17'd0, pp_rows} : done_rows;
    wire [21:0] rows_left_issue = size_len - size_issued;
    wire [21:0] rows_left_post = size_len - size_done;
    reg [4:0] next_read_rows, next_pkt_rows;
    always @(posedge clk) begin
        next_read_rows <= (rows_left_issue < {17'd0, read_rows}) ? rows_left_issue[4:0] : read_rows;
        next_pkt_rows <= (rows_left_post < {17'd0, packet_rows}) ? rows_left_post[4:0] : packet_rows;
    end
    wire [STAGE_LOG2+1:0] st_free_rows = (STAGE_LOG2+2)'(1 << STAGE_LOG2) - st_count;
    wire c2h_room = ({1'b0, rd_out} << 1) + 17'd4 <= {{(15-STAGE_LOG2){1'b0}}, st_free_rows};
    wire [STAGE_LOG2+1:0] st_unres = st_count - {{(STAGE_LOG2-4){1'b0}}, rows_res};

    // A line read still offered counts as outstanding: once the channel left
    // S_DATA nothing would take it back, and the line port would still accept
    // it (an uncounted read; found by the card's reset trial, test phase 8i).
    wire data_drained = C2H ? (rd_out == 16'd0 && !ln_valid && !hold_full && rows_res == 6'd0 && !pp_valid && !pr_valid && st_count == 0)
                            : (o_empty && wr_out == 16'd0 && !asm_full && !asm_half && lines_res == 2'd0 && !ln_valid && !rr_req);
    wire data_finished = C2H ? (done_rows == len_rows && rows_res == 6'd0)
                             : (done_rows == len_rows && wr_out == 16'd0 && !ln_valid);

    // ------------------------------------------------------------ Phase C prefetch
    localparam [2:0] PF_IDLE = 3'd0, PF_REQ = 3'd1, PF_WAIT = 3'd2, PF_READ = 3'd3, PF_FREE = 3'd4;
    reg [2:0] pfs;
    reg [15:0] fcur;              // fetch cursor: next SQ entry to read
    reg [4:0] ptag;
    reg pf_gone_q, pf_final_q;
    reg [2:0] pf_code_q;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) pf_gone_q <= 1'b0;
        else begin
            pf_gone_q <= pfs == PF_WAIT && gone_valid && gone_tag == ptag;
        end
    end
    always @(posedge clk) begin pf_code_q <= gone_code; pf_final_q <= gone_final; end
    reg [4:0] pn;                 // entries in the batch, 1..8
    reg [4:0] prq, prc;           // batch rows requested from / received out of the reorder RAM
    reg [4:0] pf_n;               // next batch size (registered; a stale value is never too large)
    reg pf_halt;                  // a fetch error was queued: fetch nothing more until reset
    reg rq_f, rr_f;               // rq_valid / rr_req currently belong to the fetcher
    reg [2:0] rr_fsr;             // fetcher reorder-RAM reads in flight (fixed 3-cycle return)
    reg started;                  // the descriptor at sq_head has started moving data
    reg rec_done, en_q;
    wire rr_fdata = rr_fsr[2] && rr_dvalid;
    wire rr_mdata = rr_dvalid && !rr_fsr[2];
    // descriptor queue: 8 x {error code, 32 B descriptor}, registered read
    reg [258:0] q [0:7];
    reg [3:0] qw, qr;
    reg [258:0] q_dout;
    wire [3:0] q_count_now = qw - qr;
    always @(posedge clk) begin
        q_count <= q_count_now;
        fetch_idx <= pf_en ? fcur : sq_head;
    end

    // Batch size, registered queue-space terms and two following stages (fit of C1: one stage missed 200 MHz
    // by 0.35 ns). The ring masks are registered too; they change only while
    // the channel is disabled. A launch waits two cycles in PF_IDLE, so pf_n
    // reflects the fetcher's own last batch; anything else that moves
    // meanwhile (queue pops, retirement, SQ_TAIL forward, a CQ post, which
    // moves cq_tail and sq_head together) only makes the true size larger.
    reg [15:0] sq_mask_q, cq_mask_q;
    reg [15:0] pn1, pn2, pn3;
    reg [1:0] pf_settle;
    reg st_pend;                  // a starved record to queue next cycle (keeps fetch_ok off the q enables)
    wire [15:0] f_ahead = (fcur - sq_head) & sq_mask;        // fetched, not retired
    wire [15:0] f_ahead_q = (fcur - sq_head) & sq_mask_q;
    wire [15:0] cq_used = (cq_tail - cq_head_v) & cq_mask_q;
    reg [15:0] cq_used_q, f_ahead_space_q;
    wire [15:0] sq_pub = (sq_tail - fcur) & sq_mask_q;       // published, not fetched
    wire [15:0] to_end = sq_mask_q - fcur + 16'd1;           // entries to the ring end
    wire [15:0] to_4k = 16'd128 - {9'd0, fcur[6:0]};
    wire [15:0] q_room = 16'd8 - {12'd0, q_count_now};
    wire [15:0] cq_room = cq_mask_q - cq_used_q - f_ahead_space_q;  // CQ slots not promised yet
    wire [15:0] n1 = sq_pub < to_end ? sq_pub : to_end;
    wire [15:0] n2 = to_4k < q_room ? to_4k : q_room;
    wire [15:0] n3 = cq_room < {11'd0, read_rows} ? cq_room : {11'd0, read_rows};
    wire [15:0] n12 = pn1 < pn2 ? pn1 : pn2;
    wire [15:0] pf_n_c = n12 < pn3 ? n12 : pn3;
    // the SQ tail moved back over fetched entries
    wire sq_back = pf_en && ((sq_tail - sq_head) & sq_mask) < f_ahead;
    reg sq_fault_q, cq_fault_q, sq_check_q;
    reg [3:0] door_state_q;
    reg [15:0] door_cookie_q;
    always @(posedge clk) begin
        door_state_q <= state;
        door_cookie_q <= (state == S_DATA || state == S_CQ) ? cookie : 16'd0;
    end
    always @(posedge clk or negedge rst_n)
        if (!rst_n) begin sq_fault_q <= 1'b0; cq_fault_q <= 1'b0; sq_check_q <= 1'b0; end
        else begin
            sq_check_q <= sq_bad || sq_back;
            sq_fault_q <= watch && (sq_bad || sq_back);
            cq_fault_q <= watch && cq_bad;
        end
    // Descriptor address and size are prepared ahead of the launch enable.
    reg [63:0] fetch_addr_q, head_addr_q, head_next_addr_q;
    reg [4:0] fetch_rows_q;
    always @(posedge clk) begin
        fetch_addr_q <= sq_base + {43'd0, fcur, 5'd0};
        head_next_addr_q <= sq_base + {43'd0, ((sq_head + 16'd1) & sq_mask), 5'd0};
        fetch_rows_q <= pf_n_c > 16'd8 ? 5'd8 : pf_n_c[4:0];
    end
    wire fetch_ok = pf_en && enable && cfg_ok && f_code == 4'd0 && !stopping && !reset_req && !eng_req
                    && !pf_halt && status == 3'd0 && !sq_check_q
                    && state != S_STOP && state != S_FAULT && state != S_RESET;

    // ------------------------------------------------------------ Phase C overlap (H2C)
    wire ov = !C2H && pf_en;
    reg [25:0] t_card [0:3];      // line address
    reg [21:0] t_len [0:3];       // rows (0: an error entry that never started)
    reg [15:0] t_cookie [0:3];
    reg [3:0] t_irq;
    reg [3:0] t_src;              // the entry is a sequencer descriptor
    reg [2:0] tag_seq [0:31];     // descriptor of each issued data tag
    reg [2:0] i_seq, cur_seq, r_seq, a_seq, p_seq;
    wire [2:0] live = i_seq - p_seq;   // allocated, CQ entry not posted (0..4)
    reg [20:0] a_cnt;             // acknowledgements for a_seq
    reg e_valid, e_ns, p_err;     // earliest error; it never started; the post in flight is it
    reg [2:0] e_seq, e_code;
    wire [2:0] o_seq = tag_seq[o_tag];
    wire [2:0] e_dist = e_seq - p_seq;
    // the head tag's descriptor is the failed one or later: drop its rows
    wire o_drop = status == ST_ABORT || (e_valid && (3'(o_seq - p_seq) >= e_dist));
    wire rel_drop = ov ? o_drop : status != 3'd0;
    wire rel_on = ov ? state != S_FAULT : state == S_DATA;
    wire [25:0] rl_card = ov ? t_card[r_seq[1:0]] : card[31:6];
    wire [21:0] r_len = t_len[r_seq[1:0]];
    wire [20:0] a_lines = t_len[a_seq[1:0]][21:1];
    // DDR write reports enter through one register: the lease's response
    // state reached a_seq through the line arbiter and this channel's
    // acknowledgement adder in one cycle (fit LREdjl, 9 levels, -0.194 ns).
    // Every use below takes the registered copy, so the channel sees a lease
    // that reports one cycle later; nothing else changes.
    reg wdone_q, werr_q;
    always @(posedge clk or negedge rst_n)
        if (!rst_n) begin wdone_q <= 1'b0; werr_q <= 1'b0; end
        else begin wdone_q <= ln_wdone; werr_q <= ln_werr; end
    wire ack_now = wdone_q || werr_q;
    // error candidates, earliest first: a DDR error (the descriptor taking
    // acknowledgements), a data tag gone (its descriptor), then the issue side
    wire c_werr = ov && werr_q;
    wire c_gone = ov && gone_valid && !(pfs == PF_WAIT && gone_tag == ptag);
    wire [2:0] c_gseq = tag_seq[gone_tag];
    wire e_take_w = c_werr && (!e_valid || 3'(a_seq - p_seq) < e_dist);
    wire e_take_g = !c_werr && c_gone && (!e_valid || 3'(c_gseq - p_seq) < e_dist);
    wire e_take_i = !e_valid && !c_werr && !c_gone;    // issue-side errors are the newest
    wire ov_drained = data_drained && owned == 6'd0 && pfs == PF_IDLE && !(rq_valid && !rq_f);
    reg seq_open_q, seq_flush_q;
    assign seq_open = seq_open_q;
    assign seq_flush = seq_flush_q;
    always @(posedge clk or negedge rst_n)
        if (!rst_n) begin seq_open_q <= 1'b0; seq_flush_q <= 1'b0; end
        else begin
            seq_open_q <= watch && f_code == 4'd0 && state != S_STOP && status == 3'd0 && !e_valid;
            seq_flush_q <= state == S_RESET;
        end
    reg posted_done_q, quiet_q;
    always @(posedge clk or negedge rst_n)
        if (!rst_n) begin posted_done_q <= 1'b0; quiet_q <= 1'b0; end
        else begin posted_done_q <= posted_done; quiet_q <= state == S_RESET; end
    // host entries among the live ones (sequencer entries never move SQ_HEAD)
    wire [2:0] h_live = {2'd0, live > 3'd0 && !t_src[p_seq[1:0]]} + {2'd0, live > 3'd1 && !t_src[2'(p_seq + 3'd1)]}
                      + {2'd0, live > 3'd2 && !t_src[2'(p_seq + 3'd2)]} + {2'd0, live > 3'd3 && !t_src[2'(p_seq + 3'd3)]};
    wire [15:0] n_started = ov ? {13'd0, h_live} - {15'd0, e_ns && !t_src[e_seq[1:0]]} : {15'd0, started};

    // H2C release control.
    wire head_ready = !o_empty && done_bm[o_tag];
    // Pop the head: a tag the pool took away; a done tag being dropped (an
    // error drain) that has not started moving; or the last row of the head
    // arrived. With overlap, a tag is released only when its descriptor is
    // the one being released (r_seq), so lines get the right card address.
    wire h2c_pop = !C2H && rel_on && !o_empty
                   && (gone_bm[o_tag]
                       || (head_ready && rel_drop && rel_row == 5'd0 && !rr_req)
                       || (head_ready && rr_mdata && rel_got + 5'd1 == o_rows));
    wire rel_issue = !C2H && rel_on && head_ready && !gone_bm[o_tag] && !rr_req
                     && rel_row != o_rows && (!rel_drop || rel_row != 5'd0)
                     && (rel_row[0] || lines_res != 2'd2)
                     && (!ov || rel_drop || o_seq == r_seq);
    // Back-to-back: on a grant, request the head's next row at once under the
    // same rules, so a tag moves one row per cycle instead of one per two.
    wire [4:0] rel_row1 = rel_row + 5'd1;
    wire rel_cont = !C2H && rel_on && rr_req && rr_gnt && !rr_f && !gone_bm[o_tag]
                    && rel_row1 != o_rows && (rel_row1[0] || lines_res != 2'd2);

    // the H2C mover will raise rq_valid / free a tag this cycle
    wire mv_rq_want = !C2H && (state == S_DATA || state == S_FAULT) && status == 3'd0
                      && issued_rows != len_rows && !o_full;
    wire free_valid_now = !C2H && h2c_pop;

    // ------------------------------------------------------------ watchdogs
    // DDR: something is owed by DDR (a line offered and not taken, a write
    // not acknowledged, a read response we are ready to take) and nothing
    // has moved. Our own backpressure (C2H staging full) does not count.
    wire ddr_prog = (ln_valid && ln_ready) || wdone_q || werr_q || (ln_rvalid && ln_rready);
    wire ddr_wait = (ln_valid && !ln_ready) || (C2H ? (rd_out != 16'd0 && ln_rready) : wr_out != 16'd0);
    // Posted: this channel's packet waits for, or is stuck in, the posted
    // stream while bus mastering is on (bus mastering off pauses, by design).
    reg [11:0] wd_ddr;
    reg [13:0] wd_post;
    reg ddr_dead, post_dead;
    assign active = state == S_DATA;
    assign quiet = state == S_RESET;
    wire mover = state == S_DATA || state == S_FAULT;   // handshakes finish even when frozen
    // Order FIFO push and pop exactly as the data mover below applies them.
    wire o_push = !C2H && mover && rq_valid && rq_grant && !rq_f;
    wire o_pop = !C2H && (mover || ov) && h2c_pop;
    wire [9:0] o_wdata = {rq_tag, rq_rows};
    wire [4:0] o_r1 = o_rd[4:0] + 5'd1;
    wire [4:0] o_r2 = o_rd[4:0] + 5'd2;
    wire [9:0] o_h0_stay = (o_push && o_wr[4:0] == o_rd[4:0]) ? o_wdata : o_h0;
    wire [9:0] o_h1_stay = (o_push && o_wr[4:0] == o_r1) ? o_wdata : o_h1;
    wire [9:0] o_h1_next = (o_push && o_wr[4:0] == o_r2) ? o_wdata : ofifo[o_r2];
    always @(posedge clk or negedge rst_n)
        if (!rst_n) begin
            o_h0 <= 10'd0; o_h1 <= 10'd0;
        end else if (o_pop) begin
            o_h0 <= o_h1_stay; o_h1 <= o_h1_next;
        end else begin
            o_h0 <= o_h0_stay; o_h1 <= o_h1_stay;
        end
    // synthesis translate_off
    always @(posedge clk) if (rst_n) begin
        if (o_wr != o_rd && o_h0 !== ofifo[o_rd[4:0]])
            $fatal(1, "goblindma_channel: order FIFO head register %h != ofifo[%0d] %h", o_h0, o_rd[4:0], ofifo[o_rd[4:0]]);
        if (6'(o_wr - o_rd) >= 6'd2 && o_h1 !== ofifo[o_r1])
            $fatal(1, "goblindma_channel: order FIFO next register %h != ofifo[%0d] %h", o_h1, o_r1, ofifo[o_r1]);
    end
    // synthesis translate_on

    // ------------------------------------------------------------ main FSM
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
            phase <= 1'b1;
            sq_head <= 16'd0;
            cq_tail <= 16'd0;
            err_code <= 3'd0;
            err_cookie <= 16'd0;
            status <= 3'd0;
            owned <= 6'd0;
            rq_valid <= 1'b0;
            free_valid <= 1'b0;
            rr_req <= 1'b0;
            pp_valid <= 1'b0;
            ln_valid <= 1'b0;
            idle <= 1'b1;
            o_wr <= 6'd0; o_rd <= 6'd0;
            done_bm <= 32'd0; gone_bm <= 32'd0; final_bm <= 32'd0;
            rel_row <= 5'd0; rel_got <= 5'd0; lines_res <= 2'd0;
            asm_half <= 1'b0; asm_full <= 1'b0;
            wr_out <= 16'd0; rd_out <= 16'd0;
            hold_full <= 1'b0; hold_half <= 1'b0;
            st_wr_valid <= 1'b0; rows_res <= 6'd0; st_drop <= 1'b0;
            issued_rows <= 22'd0; done_rows <= 22'd0;
            rr_q <= 1'b0; er_q <= 1'b0; abort_pend <= 1'b0; soft_pend <= 1'b0;
            f_code <= 4'd0; f_state <= 4'd0; f_hard <= 1'b0; f_cookie <= 16'd0;
            reset_gen <= 4'd0; cq_head_v <= 16'd0;
            wd_ddr <= 12'd0; wd_post <= 14'd0;
            ddr_dead <= DDR_WD_TICKS == 0; post_dead <= POST_WD_TICKS == 0;
            pfs <= PF_IDLE; fcur <= 16'd0; pf_n <= 5'd0; pf_halt <= 1'b0; pf_settle <= 2'd0; st_pend <= 1'b0; issue_idx <= 16'd0;
            rq_f <= 1'b0; rr_f <= 1'b0; rr_fsr <= 3'd0; started <= 1'b0;
            qw <= 4'd0; qr <= 4'd0; rec_done <= 1'b0; en_q <= 1'b0; stop_rec <= 60'd0;
            i_seq <= 3'd0; cur_seq <= 3'd0; r_seq <= 3'd0; a_seq <= 3'd0; p_seq <= 3'd0;
            a_cnt <= 21'd0; e_valid <= 1'b0; e_ns <= 1'b0; p_err <= 1'b0; e_seq <= 3'd0; e_code <= 3'd0;
            src <= 1'b0; pick_seq <= 1'b0; err_src <= 1'b0; stop_src <= 1'b0;
            sl_take <= 1'b0; rc_valid <= 1'b0; t_src <= 4'd0;
        end else begin
            free_valid <= 1'b0;
            sl_take <= 1'b0;
            rc_valid <= 1'b0;
            st_wr_valid <= 1'b0;
            idle <= (state == S_IDLE || state == S_STOP) && owned == 6'd0 && !abort_pend && pfs == PF_IDLE
                    && (!ov || state == S_STOP || live == 3'd0) && !seq_busy;

            // ---- reset requests (edges) and faults
            rr_q <= reset_req;
            er_q <= eng_req;
            if (((reset_req && !rr_q) || (eng_req && !er_q)) && !f_hard) abort_pend <= 1'b1;
            if (watch && !cq_bad) cq_head_v <= cq_head;
            // soft faults: the first one is kept until a reset
            head_addr_q <= sq_base + {43'd0, sq_head, 5'd0};
            if (f_code == 4'd0 && (sq_fault_q || cq_fault_q)) begin
                f_code <= sq_fault_q ? F_SQ_TAIL : F_CQ_HEAD;
                f_state <= door_state_q; f_cookie <= door_cookie_q;
                soft_pend <= 1'b1;
            end
            if (f_code == 4'd0 && enable && !cfg_ok && state == S_IDLE && !abort_pend && !reset_req) begin
                f_code <= F_CONFIG; f_state <= S_IDLE; f_cookie <= 16'd0;
                soft_pend <= 1'b1;
            end
            // watchdogs (ticks are ~5.12 us)
            if (!ddr_wait || ddr_prog) begin
                wd_ddr <= 12'd0; ddr_dead <= DDR_WD_TICKS == 0;
            end else if (tick && !ddr_dead) begin
                wd_ddr <= wd_ddr + 12'd1;
                ddr_dead <= wd_ddr + 12'd1 == 12'(DDR_WD_TICKS);
            end
            if (!post_wait || !bme) begin
                wd_post <= 14'd0; post_dead <= POST_WD_TICKS == 0;
            end else if (tick && !post_dead) begin
                wd_post <= wd_post + 14'd1;
                post_dead <= wd_post + 14'd1 == 14'(POST_WD_TICKS);
            end
            if ((ddr_dead || post_dead) && !f_hard) begin
                f_code <= ddr_dead ? F_DDR_WD : F_POST_WD;
                f_state <= state; f_hard <= 1'b1;
                f_cookie <= (state == S_DATA || state == S_CQ) ? cookie : 16'd0;
                abort_pend <= 1'b0; soft_pend <= 1'b0;
                rq_valid <= 1'b0;
                if (status == 3'd0) status <= ST_ABORT;
                state <= S_FAULT;
            end

            // ---- tag bookkeeping common to all states
            // the fetcher's batch tag is handled by the fetcher alone
            if (done_valid && !(pfs == PF_WAIT && done_tag == ptag)) done_bm[done_tag] <= 1'b1;
            if (gone_valid && !(pfs == PF_WAIT && gone_tag == ptag)) begin
                if (!(state == S_FWAIT && gone_tag == ftag)) begin
                    gone_bm[gone_tag] <= 1'b1;
                    final_bm[gone_tag] <= gone_final;
                end
                if (status == 3'd0) status <= gone_code;
            end
            // a final gone tag stays owned until this channel frees it
            owned <= owned + {5'd0, rq_valid && rq_grant}
                     - {5'd0, gone_valid && !gone_final} - {5'd0, free_valid};

            // ---- DDR acknowledgements (H2C)
            if (!C2H) begin
                wr_out <= wr_out + {15'd0, ln_valid && ln_ready} - {15'd0, wdone_q || werr_q};
                if (werr_q && status == 3'd0) status <= ST_DDR;
            end
            // overlap: the earliest descriptor an error hits
            if (e_take_w) begin e_valid <= 1'b1; e_seq <= a_seq; e_code <= ST_DDR; e_ns <= 1'b0; end
            else if (e_take_g) begin e_valid <= 1'b1; e_seq <= c_gseq; e_code <= gone_code; e_ns <= 1'b0; end

            if (!(ddr_dead || post_dead) || f_hard) case (state)
                S_IDLE: begin
                    if (abort_pend) begin
                        state <= S_RESET;
                    end else if (soft_pend) begin
                        status <= ST_ABORT;
                        state <= S_FAULT;
                    end else if (!reset_req && !eng_req && enable && cfg_ok && f_code == 4'd0
                                 && (!ov || (live != 3'd4 && status == 3'd0))) begin
                        // host: the prefetch queue head (its CQ slot is
                        // reserved) or the ring; sequencer: the slot. Round
                        // robin when both are ready.
                        if (sl_valid && (!host_rdy || !pick_seq)) begin
                            desc <= sl_desc;
                            sl_take <= 1'b1;
                            src <= 1'b1; pick_seq <= 1'b1;
                            status <= 3'd0;
                            state <= S_CHECK;
                        end else if (host_rdy) begin
                            src <= 1'b0; pick_seq <= 1'b0;
                            status <= 3'd0;
                            if (pf_en) begin
                                state <= S_QPOP;
                            end else begin
                                rq_valid <= 1'b1;
                                rq_addr <= head_addr_q;
                                rq_rows <= 5'd1;
                                state <= S_FETCH;
                            end
                        end
                    end
                end
                S_FETCH: if (rq_grant) begin
                    rq_valid <= 1'b0;
                    ftag <= rq_tag;
                    state <= S_FWAIT;
                end else if (stopping) begin
                    rq_valid <= 1'b0;
                    status <= ST_ABORT;
                    state <= exit_state;
                end else if (starved) begin
                    // the descriptor cannot be fetched: consume the SQ entry
                    // with status 5 and cookie 0
                    rq_valid <= 1'b0;
                    cookie <= 16'd0; len_rows <= 22'd0; irq <= 1'b0;
                    status <= ST_STARVED;
                    state <= S_CQ;
                end
                S_FWAIT: begin
                    if (gone_valid && gone_tag == ftag) begin
                        if (gone_final) begin free_valid <= 1'b1; free_tag <= ftag; end
                        cookie <= 16'd0; len_rows <= 22'd0; irq <= 1'b0;
                        if (stopping) begin status <= ST_ABORT; state <= exit_state; end
                        else state <= S_CQ;
                    end else if (done_valid && done_tag == ftag) begin
                        rr_req <= 1'b1; rr_addr <= {ftag, 4'd0};
                        state <= S_FREAD;
                    end
                end
                S_FREAD: if (rr_gnt) begin rr_req <= 1'b0; state <= S_FDATA; end
                S_FDATA: if (rr_dvalid) begin
                    desc <= rr_data;
                    done_bm[ftag] <= 1'b0;
                    free_valid <= 1'b1; free_tag <= ftag;
                    state <= S_CHECK;
                end
                S_QPOP: if (stopping) begin
                    status <= ST_ABORT;
                    state <= exit_state;
                end else begin
                    // q_dout holds the head (read registered while in S_IDLE)
                    qr <= qr + 4'd1;
                    desc <= q_dout[255:0];
                    if (q_dout[258:256] != 3'd0) begin
                        // fetch error or starvation: report it at its place, cookie 0
                        cookie <= 16'd0; len_rows <= 22'd0; irq <= 1'b0;
                        status <= q_dout[258:256];
                        if (ov) begin
                            t_len[i_seq[1:0]] <= 22'd0; t_cookie[i_seq[1:0]] <= 16'd0; t_irq[i_seq[1:0]] <= 1'b0;
                            t_card[i_seq[1:0]] <= 26'd0; t_src[i_seq[1:0]] <= 1'b0;
                            i_seq <= i_seq + 3'd1;
                            if (e_take_i) begin e_valid <= 1'b1; e_seq <= i_seq; e_code <= q_dout[258:256]; e_ns <= 1'b1; end
                            state <= S_DRAIN;
                        end else
                            state <= S_CQ;
                    end else begin
                        state <= S_CHECK;
                    end
                end
                S_CHECK: begin
                    cookie <= d_cookie;
                    irq <= d_flags[0];
                    host <= d_host;
                    card <= d_card[31:0];
                    len_rows <= d_len[26:5];
                    issued_rows <= 22'd0;
                    if (!ov) done_rows <= 22'd0;   // with overlap, release keeps its own count
                    if (stopping) begin
                        status <= ST_ABORT;
                        state <= exit_state;
                    end else begin
                        if (ov) begin
                            t_card[i_seq[1:0]] <= d_card[31:6];
                            t_len[i_seq[1:0]] <= d_ok ? d_len[26:5] : 22'd0;
                            t_cookie[i_seq[1:0]] <= d_cookie;
                            t_irq[i_seq[1:0]] <= d_flags[0];
                            t_src[i_seq[1:0]] <= src;
                            cur_seq <= i_seq;
                            i_seq <= i_seq + 3'd1;
                        end
                        if (!d_ok) begin
                            status <= ST_DESC;
                            if (ov && e_take_i) begin e_valid <= 1'b1; e_seq <= i_seq; e_code <= ST_DESC; e_ns <= 1'b1; end
                            state <= ov ? S_DRAIN : S_CQ;
                        end else begin
                            started <= !src;
                            state <= S_DATA;
                        end
                    end
                end
                S_DATA: if (ov) begin
                    // issue side only; errors and stops leave through S_DRAIN
                    if (starved && rq_valid && !rq_f && status == 3'd0) begin
                        status <= ST_STARVED;
                        if (e_take_i) begin e_valid <= 1'b1; e_seq <= cur_seq; e_code <= ST_STARVED; e_ns <= 1'b0; end
                    end else if (issued_rows == len_rows && !(rq_valid && !rq_f)) begin
                        state <= S_IDLE;
                    end
                end else begin
                    if (stopping && status == 3'd0) begin
                        status <= ST_ABORT;     // drain like an error, then leave without a CQ entry
                    end else if (starved && rq_valid && !rq_f && status == 3'd0) begin
                        status <= ST_STARVED;   // the error branch drains next cycle
                    end else if (status != 3'd0) begin
                        // error: stop issuing, drain, then report
                        if (!rq_f) rq_valid <= 1'b0;
                        // C2H: an offered packet is granted first (its rows are
                        // in staging); only unreserved rows are dropped
                        if (C2H) st_drop <= rows_res == 6'd0 && !pp_valid;
                        if (data_drained && !(rq_valid && !rq_f) && owned == 6'd0 && pfs == PF_IDLE) begin
                            st_drop <= 1'b0;
                            state <= stopping ? exit_state : S_CQ;
                        end
                    end else if (data_finished) begin
                        state <= S_CQ;
                    end
                end
                S_CQ: if (src) begin
                    // a sequencer descriptor completes to the sink, not the CQ
                    rc_valid <= 1'b1;
                    rc_status <= status;
                    rc_bytes <= status == 3'd0 ? {len_rows, 5'd0} : 27'd0;
                    if (stopping) begin
                        status <= ST_ABORT;
                        state <= exit_state;
                    end else if (status != 3'd0) begin
                        err_code <= status; err_cookie <= cookie; err_src <= 1'b1;
                        state <= S_STOP;
                    end else begin
                        state <= S_IDLE;
                    end
                end else begin
                    if (!pp_valid) begin
                        pp_valid <= 1'b1;
                        pp_addr <= cq_base + {44'd0, cq_tail, 4'd0};
                        pp_rows <= 5'd1;
                        pp_half <= 1'b1;
                        pp_msi <= (irq || status != 3'd0) && msi_en;   // errors always interrupt
                        pp_cq <= {32'd0,
                                  15'd0, phase, (sq_head + 16'd1) & sq_mask,
                                  13'd0, status, cookie,
                                  status == 3'd0 ? {5'd0, len_rows, 5'd0} : 32'd0};
                    end else if (pp_grant) begin
                        pp_valid <= 1'b0;
                        started <= 1'b0;
                        sq_head <= (sq_head + 16'd1) & sq_mask;
                    head_addr_q <= head_next_addr_q;
                        if (((cq_tail + 16'd1) & cq_mask) == 16'd0) phase <= ~phase;
                        cq_tail <= (cq_tail + 16'd1) & cq_mask;
                        if (stopping) begin
                            status <= ST_ABORT;
                            state <= exit_state;
                        end else if (status != 3'd0) begin
                            err_code <= status; err_cookie <= cookie; err_src <= 1'b0;
                            state <= S_STOP;
                        end else begin
                            state <= S_IDLE;
                        end
                    end
                end
                S_STOP: if (abort_pend) begin
                    state <= S_RESET;
                end else if (soft_pend) begin
                    status <= ST_ABORT;
                    state <= S_FAULT;
                end
                S_FAULT: if (!f_hard && abort_pend) state <= S_RESET;
                // Acknowledge only when nothing of this channel is left:
                // no tag owned, and every posted write (data or CQ entry)
                // already on tx_st ahead of any later register completion.
                // overlap: drop and drain; a reset or fault leaves, an error
                // waits for the retire side to post its entry (S_STOP)
                S_DRAIN: if (ov_drained && !pp_valid && stopping) state <= exit_state;
                S_RESET: if (owned == 6'd0 && quiet_q && posted_done_q && !pp_valid && pfs == PF_IDLE && !rq_valid && seq_flush_q && seq_flushed) begin
                    sq_head <= 16'd0; cq_tail <= 16'd0; phase <= 1'b1; cq_head_v <= 16'd0;
                    i_seq <= 3'd0; r_seq <= 3'd0; a_seq <= 3'd0; p_seq <= 3'd0; a_cnt <= 21'd0;
                    e_valid <= 1'b0; e_ns <= 1'b0; done_rows <= 22'd0;
                    fcur <= 16'd0; qw <= 4'd0; qr <= 4'd0; pf_halt <= 1'b0; started <= 1'b0;
                    err_code <= 3'd0; err_cookie <= 16'd0; status <= 3'd0; err_src <= 1'b0; src <= 1'b0;
                    f_code <= 4'd0; f_state <= 4'd0; f_cookie <= 16'd0;
                    abort_pend <= 1'b0; soft_pend <= 1'b0;
                    reset_gen <= reset_gen + 4'd1;
                    state <= S_IDLE;
                end
                default: state <= S_IDLE;
            endcase

            // ================================================ H2C data mover
            if (!C2H && (mover || ov)) begin
                // issue reads (with overlap, release runs in every state)
                if (mover && rq_valid && rq_grant && !rq_f) begin
                    rq_valid <= 1'b0;
                    ofifo[o_wr[4:0]] <= {rq_tag, rq_rows};
                    tag_seq[rq_tag] <= cur_seq;
                    o_wr <= o_wr + 6'd1;
                    issued_rows <= issued_rows + {17'd0, rq_rows};
                end else if (mover && !rq_valid && status == 3'd0 && issued_rows != len_rows && !o_full) begin
                    rq_valid <= 1'b1;
                    rq_addr <= host + {37'd0, issued_rows, 5'd0};
                    rq_rows <= next_read_rows;
                end
                // Release the head tag in request order: one RAM row per
                // grant, back to back while allowed; a new line (even row)
                // starts only while fewer than two lines are reserved (one
                // assembling, one at DDR).
                if (h2c_pop) begin
                    o_rd <= o_rd + 6'd1;
                    rel_row <= 5'd0;
                    rel_got <= 5'd0;
                    if (gone_bm[o_tag]) begin
                        gone_bm[o_tag] <= 1'b0;
                        // a read ended by UR/CA goes back to the pool
                        if (final_bm[o_tag]) begin
                            final_bm[o_tag] <= 1'b0;
                            free_valid <= 1'b1; free_tag <= o_tag;
                        end
                    end else begin
                        done_bm[o_tag] <= 1'b0;
                        free_valid <= 1'b1; free_tag <= o_tag;
                    end
                end else begin
                    if (rr_req && rr_gnt && !rr_f) begin
                        rr_req <= rel_cont;
                        rr_addr <= {o_tag, rel_row1[3:0]};
                        rel_row <= rel_row1;
                    end else if (rel_issue) begin
                        rr_req <= 1'b1;
                        rr_addr <= {o_tag, rel_row[3:0]};
                    end
                    if (rr_mdata) rel_got <= rel_got + 5'd1;
                end
                lines_res <= lines_res + {1'b0, (rel_issue && !rel_row[0]) || (rel_cont && !rel_row1[0])}
                             - {1'b0, ln_valid && ln_ready};
                // assemble lines and write them to DDR
                if (rr_mdata) begin
                    if (!asm_half) begin asm_lo <= rr_data; asm_half <= 1'b1; end
                    else begin asm_line <= {rr_data, asm_lo}; asm_half <= 1'b0; asm_full <= 1'b1; end
                end
                if (ln_valid && ln_ready) begin
                    ln_valid <= 1'b0;
                    done_rows <= done_rows + 22'd2;
                end
                if (asm_full && (!ln_valid || ln_ready)) begin
                    ln_valid <= 1'b1;
                    ln_addr <= rl_card + {5'd0, done_rows[21:1]} + {25'd0, ln_valid && ln_ready};
                    ln_wdata <= asm_line;
                    asm_full <= 1'b0;
                end
            end

            // ================================================ C2H data mover
            if (C2H && mover) begin
                // DDR line reads
                if (ln_valid && ln_ready) begin
                    ln_valid <= 1'b0;
                    issued_rows <= issued_rows + 22'd2;
                end else if (!ln_valid && status == 3'd0 && issued_rows != len_rows && c2h_room) begin
                    ln_valid <= 1'b1;
                    ln_addr <= card[31:6] + {5'd0, issued_rows[21:1]};
                end
                rd_out <= rd_out + {15'd0, ln_valid && ln_ready} - {15'd0, ln_rvalid && ln_rready};
                // responses into the staging FIFO, low row first: one row
                // per cycle, and the next line is taken in the cycle its
                // predecessor's high row leaves (2 cycles per line).
                if (hold_take) begin
                    st_wr_valid <= 1'b1;
                    st_wr_data <= hold_half ? hold[511:256] : hold[255:0];
                    hold_half <= ~hold_half;
                    if (hold_half) hold_full <= 1'b0;
                end
                if (ln_rvalid && ln_rready) begin
                    hold <= ln_rdata;
                    if (ln_rerr != 4'd0 && status == 3'd0) status <= ST_DDR;
                    hold_full <= status == 3'd0 && ln_rerr == 4'd0;   // drop data after an error
                    hold_half <= 1'b0;
                end
                // posted packets
                if (pp_valid && pp_grant) begin
                    pp_valid <= 1'b0;
                    done_rows <= done_rows + {17'd0, pp_rows};
                end else if (!pp_valid && status == 3'd0 && done_rows != len_rows
                             && st_unres >= {{(STAGE_LOG2-3){1'b0}}, next_pkt_rows}) begin
                    pp_valid <= 1'b1;
                    pp_addr <= host + {37'd0, done_rows, 5'd0};
                    pp_rows <= next_pkt_rows;
                    pp_half <= 1'b0;
                    pp_msi <= 1'b0;
                end
                rows_res <= rows_res + ((pp_valid && pp_grant) ? {1'b0, pp_rows} : 6'd0) - {5'd0, pr_pop};
            end

            // ================================================ Phase C overlap (H2C)
            if (ov) begin
                // an error or a stop: the issue side goes to S_DRAIN
                if ((state == S_IDLE || state == S_QPOP || state == S_CHECK || state == S_DATA)
                    && (stopping || status != 3'd0)) begin
                    if (!rq_f) rq_valid <= 1'b0;
                    if (stopping && status == 3'd0) status <= ST_ABORT;
                    state <= S_DRAIN;
                end
                // Release and acknowledgement cursors stand still in S_RESET:
                // everything is drained, and the reset clears them (these
                // assignments come later and would undo that).
                // release: the descriptor's last line was taken by DDR
                if (state != S_RESET && r_seq != i_seq && done_rows == r_len && !(e_valid && 3'(r_seq - p_seq) >= e_dist)) begin
                    r_seq <= r_seq + 3'd1;
                    done_rows <= 22'd0;
                end
                // acknowledgements, in issue order
                if (state == S_RESET) begin
                end else if (a_seq != r_seq && a_cnt + {20'd0, ack_now} == a_lines) begin
                    a_seq <= a_seq + 3'd1;
                    a_cnt <= 21'd0;
                end else begin
                    a_cnt <= a_cnt + {20'd0, ack_now};
                end
                // retire: post CQ entries in order
                if (pp_valid && pp_grant) begin
                    pp_valid <= 1'b0;
                    sq_head <= (sq_head + 16'd1) & sq_mask;
                    head_addr_q <= head_next_addr_q;
                    if (((cq_tail + 16'd1) & cq_mask) == 16'd0) phase <= ~phase;
                    cq_tail <= (cq_tail + 16'd1) & cq_mask;
                    p_seq <= p_seq + 3'd1;
                    if (p_err) begin
                        err_code <= e_code; err_cookie <= t_cookie[p_seq[1:0]]; err_src <= 1'b0;
                        e_ns <= 1'b0;
                        state <= S_STOP;
                    end
                end else if (!pp_valid && live != 3'd0 && !stopping
                             && state != S_FAULT && state != S_RESET && state != S_STOP && t_src[p_seq[1:0]]) begin
                    // a sequencer entry: its record goes to the sink at once
                    if (p_seq != a_seq && !(e_valid && p_seq == e_seq)) begin
                        rc_valid <= 1'b1; rc_status <= 3'd0; rc_bytes <= {t_len[p_seq[1:0]], 5'd0};
                        p_seq <= p_seq + 3'd1;
                    end else if (e_valid && p_seq == e_seq && state == S_DRAIN && ov_drained) begin
                        rc_valid <= 1'b1; rc_status <= e_code; rc_bytes <= 27'd0;
                        p_seq <= p_seq + 3'd1;
                        err_code <= e_code; err_cookie <= t_cookie[p_seq[1:0]]; err_src <= 1'b1;
                        e_ns <= 1'b0;
                        state <= S_STOP;
                    end
                end else if (!pp_valid && live != 3'd0 && !stopping
                             && state != S_FAULT && state != S_RESET && state != S_STOP) begin
                    if (p_seq != a_seq && !(e_valid && p_seq == e_seq)) begin
                        pp_valid <= 1'b1; p_err <= 1'b0;
                        pp_msi <= t_irq[p_seq[1:0]] && msi_en;
                        pp_cq <= {32'd0, 15'd0, phase, (sq_head + 16'd1) & sq_mask,
                                  13'd0, 3'd0, t_cookie[p_seq[1:0]], {5'd0, t_len[p_seq[1:0]], 5'd0}};
                    end else if (e_valid && p_seq == e_seq && state == S_DRAIN && ov_drained) begin
                        pp_valid <= 1'b1; p_err <= 1'b1;
                        pp_msi <= msi_en;                // errors always interrupt
                        pp_cq <= {32'd0, 15'd0, phase, (sq_head + 16'd1) & sq_mask,
                                  13'd0, e_code, t_cookie[p_seq[1:0]], 32'd0};
                    end
                    pp_addr <= cq_base + {44'd0, cq_tail, 4'd0};
                    pp_rows <= 5'd1;
                    pp_half <= 1'b1;
                end
            end

            // ================================================ Phase C fetcher
            // The H2C mover keeps priority on both shared ports: the fetcher
            // raises rq_valid only when the mover will not, and rr_req only
            // when the mover is not releasing.
            rr_fsr <= {rr_fsr[1:0], rr_req && rr_gnt && rr_f};
            sq_mask_q <= sq_mask; cq_mask_q <= cq_mask;
            cq_used_q <= cq_used; f_ahead_space_q <= f_ahead_q;
            issue_idx <= (sq_head + n_started) & sq_mask;
            pn1 <= n1; pn2 <= n2; pn3 <= n3;
            pf_n <= pf_n_c > 16'd8 ? 5'd8 : pf_n_c[4:0];
            pf_settle <= pfs != PF_IDLE ? 2'd0 : pf_settle == 2'd2 ? 2'd2 : pf_settle + 2'd1;
            if (!pf_en) fcur <= sq_head;   // prefetch off: nothing fetched ahead
            st_pend <= 1'b0;
            if (st_pend && !stopping && state != S_STOP && state != S_FAULT && state != S_RESET) begin
                // pf_halt is set, so no fetch data can arrive in this cycle
                q[qw[2:0]] <= {ST_STARVED, 256'd0};
                qw <= qw + 4'd1;
            end
            if (rr_fdata) begin
                prc <= prc + 5'd1;
                if (!pf_halt && !stopping && state != S_STOP && state != S_FAULT && state != S_RESET) begin
                    q[qw[2:0]] <= {3'd0, rr_data};
                    qw <= qw + 4'd1;
                end
            end
            case (pfs)
                PF_IDLE: if (fetch_ok && pf_settle == 2'd2 && pf_n != 5'd0 && !rq_valid && !mv_rq_want) begin
                    rq_valid <= 1'b1; rq_f <= 1'b1;
                    rq_addr <= fetch_addr_q;
                    rq_rows <= fetch_rows_q;
                    pn <= fetch_rows_q;
                    pfs <= PF_REQ;
                end
                PF_REQ: if (rq_valid && rq_grant) begin
                    rq_valid <= 1'b0; rq_f <= 1'b0;
                    ptag <= rq_tag;
                    fcur <= (fcur + {11'd0, pn}) & sq_mask;
                    pfs <= PF_WAIT;
                end else if (!fetch_ok || starved) begin
                    rq_valid <= 1'b0; rq_f <= 1'b0;
                    if (fetch_ok && starved) begin
                        // as v1.5: the entry is consumed with status 5, cookie 0
                        // (its queue record is written next cycle, st_pend)
                        st_pend <= 1'b1;
                        fcur <= (fcur + 16'd1) & sq_mask;
                        pf_halt <= 1'b1;
                    end
                    pfs <= PF_IDLE;
                end
                PF_WAIT: if (pf_gone_q) begin
                    // the batch read failed: its first entry reports it
                    if (!pf_halt && !stopping) begin
                        q[qw[2:0]] <= {pf_code_q, 256'd0};
                        qw <= qw + 4'd1;
                    end
                    pf_halt <= 1'b1;
                    // a read ended by UR/CA is ours to free; otherwise quarantined
                    pfs <= pf_final_q ? PF_FREE : PF_IDLE;
                end else if (done_valid && done_tag == ptag) begin
                    prq <= 5'd0; prc <= 5'd0;
                    pfs <= PF_READ;
                end
                PF_READ: begin
                    if (rr_req && rr_f && rr_gnt) begin
                        rr_addr <= {ptag, prq[3:0] + 4'd1};
                        prq <= prq + 5'd1;
                        if (prq + 5'd1 == pn) begin rr_req <= 1'b0; rr_f <= 1'b0; end
                    end else if (!rr_req && !rel_issue && prq != pn) begin
                        rr_req <= 1'b1; rr_f <= 1'b1;
                        rr_addr <= {ptag, prq[3:0]};
                    end
                    if (rr_fdata && prc + 5'd1 == pn) pfs <= PF_FREE;
                end
                PF_FREE: if (!(free_valid_now)) begin
                    free_valid <= 1'b1; free_tag <= ptag;
                    pfs <= PF_IDLE;
                end
                default: pfs <= PF_IDLE;
            endcase

            // ================================================ stop record
            en_q <= enable;
            if (enable && !en_q) begin stop_rec[0] <= 1'b0; stop_src <= 1'b0; end
            if (state == S_IDLE) rec_done <= 1'b0;
            else if ((state == S_STOP || state == S_RESET || state == S_FAULT) && !rec_done) begin
                rec_done <= 1'b1;
                stop_src <= state == S_STOP && err_src;
                stop_rec <= {pf_en ? fcur : (sq_head + n_started) & sq_mask,
                             (sq_head + n_started) & sq_mask, sq_head,
                             state == S_STOP ? status : 3'd0, stop_rec[8:1] + 8'd1, 1'b1};
            end
        end
    end

    // registered queue read: the head, for S_QPOP
    always @(posedge clk) q_dout <= q[qr[2:0]];

    // synthesis translate_off
    /* verilator lint_off SYNCASYNCNET */
    always @(posedge clk) if (rst_n && C2H && st_wr_valid && !st_wr_ready)
        $display("%m: staging overflow");
    /* verilator lint_on SYNCASYNCNET */
    // synthesis translate_on
endmodule
`default_nettype wire

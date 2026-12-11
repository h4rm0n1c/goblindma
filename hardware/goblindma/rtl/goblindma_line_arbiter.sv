`default_nettype none
// Shared engine line port. The role select is a register; the DMA-only
// selection retains the 2.5 zero-bubble arbitration path.
module goblindma_line_arbiter (
    input wire clk, rst_n,
    input wire [18:0] pol_cfg,
    input wire [7:0] role_batch, c2h_batch,
    input wire [1:0] dma_valid,
    output wire [1:0] dma_ready,
    input wire [51:0] dma_addr,
    input wire [511:0] dma_wdata,
    input wire [63:0] dma_be,
    output wire ln_role,
    input wire role_refused,
    input wire role_valid, role_write, role_flush,
    output wire role_ready, role_draining, role_stall,
    input wire [25:0] role_addr,
    input wire [511:0] role_wdata,
    input wire [63:0] role_be,
    output wire [1:0] rd_valid,
    input wire [1:0] rd_ready,
    output wire [1:0] wr_done, wr_error,
    output wire ln_valid, ln_write,
    input wire ln_ready,
    output wire [25:0] ln_addr,
    output wire [511:0] ln_wdata,
    output wire [63:0] ln_be,
    input wire ln_rvalid,
    output wire ln_rready,
    input wire [3:0] ln_rerr,
    input wire ln_wdone, ln_werr,
    output reg [63:0] role_stats,
    output reg [15:0] role_lookups, role_refusals,
    output wire [7:0] events
);
    reg l_last, role_sel, dma_fresh;
    reg [7:0] b_cnt, b_wait;
    reg b_late, discard;
    // Policy and weights are quasi-static (written while the channels are
    // idle). Local registered copies keep the clock-crossing mirror and the
    // default substitutions out of the per-line pick (fit mNFavL: 14 levels
    // from ctrl_mirror into the lease page compare).
    reg pol_en;
    reg [7:0] pol_idle, w_h2c, w_c2h, w_role;
    always @(posedge clk) begin
        pol_en <= pol_cfg[0];
        pol_idle <= pol_cfg[16:9];
        w_h2c <= pol_cfg[8:1];
        w_c2h <= c2h_batch;
        w_role <= role_batch;
    end
    wire [7:0] pol_batch = l_last ? w_c2h : w_h2c;
    wire own_ok = dma_valid[l_last];
    wire peer_ok = dma_valid[!l_last];
    wire b_full = b_cnt >= pol_batch;
    wire b_take_peer = peer_ok && (b_full || b_late);
    wire b_offer = own_ok || b_take_peer;
    wire l_pick = dma_fresh ? (dma_valid[1] && !dma_valid[0]) : pol_en ? (b_take_peer ? !l_last : l_last) :
                                 dma_valid[1] && (!dma_valid[0] || !l_last);
    wire dma_offer = dma_fresh ? |dma_valid : pol_en ? b_offer : |dma_valid;
    wire blocked = role_flush || discard;
    wire role_offer = role_valid && !blocked;
    wire r_space, w_space;
    assign ln_role = role_sel;
    assign ln_write = role_sel ? role_write : !l_pick;
    assign ln_valid = (role_sel ? role_offer : dma_offer) && (ln_write ? w_space : r_space);
    assign ln_addr = role_sel ? role_addr : dma_addr[26*l_pick +: 26];
    assign ln_wdata = role_sel ? role_wdata : dma_wdata;
    assign ln_be = role_sel ? role_be : dma_be;
    assign dma_ready = {2{ln_valid && ln_ready && !role_sel}} & (l_pick ? 2'b10 : 2'b01);
    assign role_ready = role_sel && ln_valid && ln_ready;
    assign role_stall = role_valid && !role_ready && !blocked;
    wire acc = ln_valid && ln_ready;
    wire [7:0] wait_next = (acc || (role_sel ? role_offer : own_ok)) ? 8'd0 :
                              b_wait == 8'hff ? b_wait : b_wait + 8'd1;
    wire [7:0] dma_weight = pol_en ? (l_pick ? w_c2h : w_h2c) : 8'd1;
    wire [7:0] next_count = dma_fresh ? 8'd1 : l_pick != l_last ? 8'd1 : b_cnt == 8'hff ? b_cnt : b_cnt + 8'd1;
    wire dma_end = acc && !role_sel && next_count >= dma_weight;
    wire [7:0] role_weight = pol_en ? w_role : 8'd1;
    wire role_end = acc && role_sel && |dma_valid && b_cnt >= role_weight - 8'd1;
    // After DMA1's batch comes role; DMA0 skips an absent DMA1. A role
    // arriving during an idle DMA owner takes over after the same idle limit.
    wire enter_role = role_offer && !role_sel &&
        ((dma_end && (l_pick || !dma_valid[1])) ||
         (!dma_offer && (b_late || !pol_en)));
    // dma_fresh chooses the first DMA turn after role; retain l_last as
    // the last actual DMA direction so the legacy switch counter is exact.
    wire leave_role = role_sel && (blocked || role_end ||
        (!role_offer && |dma_valid && (b_late || !pol_en)));
    always @(posedge clk or negedge rst_n)
        if (!rst_n) begin
            l_last <= 0; role_sel <= 0; dma_fresh <= 0; b_cnt <= 0; b_wait <= 0; b_late <= 1;
        end else begin
            b_wait <= wait_next; b_late <= wait_next >= pol_idle;
            if (acc && !role_sel) begin dma_fresh <= 0; l_last <= l_pick; b_cnt <= next_count; end
            if (acc && role_sel && b_cnt != 8'hff) b_cnt <= b_cnt + 8'd1;
            if (enter_role) begin role_sel <= 1; b_cnt <= 0; b_wait <= 0; end
            if (leave_role) begin role_sel <= 0; dma_fresh <= 1; b_cnt <= 0; b_wait <= 0; b_late <= 1; end
        end

    wire r_owner, w_owner, r_have, w_have;
    wire r_pop = ln_rvalid && ln_rready;
    wire w_pop = ln_wdone || ln_werr;
    // 512 read owners cover the lease's 256 credits. 2048 write owners cover
    // its 10-bit in-flight write accounting plus the adapter/command stages.
    goblindma_line_owners #(.LG(9)) reads (
        .clk(clk), .rst_n(rst_n), .push(acc && !ln_write), .owner(role_sel),
        .space(r_space), .pop(r_pop), .valid(r_have), .head(r_owner));
    goblindma_line_owners #(.LG(11)) writes (
        .clk(clk), .rst_n(rst_n), .push(acc && ln_write), .owner(role_sel),
        .space(w_space), .pop(w_pop), .valid(w_have), .head(w_owner));
    assign ln_rready = r_have && (r_owner ? (blocked || rd_ready[1]) : rd_ready[0]);
    assign rd_valid = {ln_rvalid && r_have && r_owner && !blocked,
                      ln_rvalid && r_have && !r_owner};
    assign wr_done = {ln_wdone && w_have && w_owner && !blocked, ln_wdone && w_have && !w_owner};
    assign wr_error = {ln_werr && w_have && w_owner && !blocked, ln_werr && w_have && !w_owner};
    reg [11:0] role_out;
    wire role_pop_read = r_pop && r_owner;
    wire role_pop_write = w_pop && w_have && w_owner;
    assign role_draining = blocked && role_out != 0;
    always @(posedge clk or negedge rst_n)
        if (!rst_n) begin
            role_out <= 0; discard <= 0; role_stats <= 0; role_lookups <= 0; role_refusals <= 0;
        end else begin
            role_out <= role_out + {11'd0, acc && role_sel} - {11'd0, role_pop_read} - {11'd0, role_pop_write};
            if (role_flush) discard <= 1;
            else if (role_out == 0) discard <= 0;
            if (acc && role_sel) begin
                role_stats[31:0] <= role_stats[31:0] + 1'b1;
                role_lookups <= role_lookups + 1'b1;
            end
            if (role_stall) role_stats[63:32] <= role_stats[63:32] + 1'b1;
            if (role_refused)
                role_refusals <= role_refusals + 1'b1;
        end
    assign events = {acc && !role_sel && l_pick != l_last && pol_en && b_full && own_ok,
                     pol_en && !dma_offer && peer_ok, 2'b00, 1'b0, &dma_valid,
                     acc && !role_sel && !l_pick, acc && !role_sel && l_pick != l_last};
endmodule

// Registered head with an empty/singleton bypass. No RAM output feeds a
// decision before registration; datapath memory and head have no reset.
/* verilator lint_off DECLFILENAME */
module goblindma_line_owners #(parameter integer LG=9) (
    input wire clk, rst_n, push, owner, pop,
    output wire space, valid,
    output reg head
);
    (* ramstyle = "M20K, no_rw_check" *) reg mem [0:(1<<LG)-1];
    reg [LG-1:0] wp, rp;
    reg [LG:0] count;
    assign space = count != (1<<LG);
    assign valid = count != 0;
    always @(posedge clk) begin
        if (push) mem[wp] <= owner;
        if (push && (count == 0 || (pop && count == 1))) head <= owner;
        else if (pop && count > 1) head <= mem[rp + {{(LG-1){1'b0}}, 1'b1}];
    end
    always @(posedge clk or negedge rst_n)
        if (!rst_n) begin wp <= 0; rp <= 0; count <= 0; end
        else begin
            if (push) wp <= wp + 1'b1;
            if (pop) rp <= rp + 1'b1;
            count <= count + {{LG{1'b0}}, push} - {{LG{1'b0}}, pop};
        end
    // synthesis translate_off
    /* verilator lint_off SYNCASYNCNET */
    always @(posedge clk) if (rst_n) begin
        if (push && !space) $fatal(1, "line owner FIFO overflow");
        if (pop && !valid) $fatal(1, "line owner FIFO underflow");
    end
    // synthesis translate_on
endmodule
`default_nettype wire

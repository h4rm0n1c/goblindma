`default_nettype none
`timescale 1ns/1ps

// Dual-clock first-word-fall-through FIFO, one entry per clock on each side.
//
//  - Gray-coded pointers cross through two async_reg flops each way.
//  - The storage is a simple dual-port RAM with a registered read, so Quartus
//    can map it to M20K (RAM_STYLE). A two-stage read pipeline keeps
//    rd_valid/rd_data registered and sustains one read per clock.
//  - wr_ready and rd_valid depend only on registers.
//  - One reset for both sides: reset_n (asynchronous assert) must be the AND
//    of both domains' resets, so the pointers never diverge. Each side is
//    released synchronously in its own clock.
//  - wr_free is a conservative count of free entries in the write domain
//    (it lags reads by the synchronizer delay).
//  - rd_written is the number of entries ever written (modulo 2*DEPTH) as seen
//    in the read domain, registered after the Gray decode. It lags writes, so
//    a reader that counts its own pops can tell when a whole multi-entry
//    record has crossed; unused, it is removed by synthesis.
module async_fifo #(
    parameter integer WIDTH = 32,
    parameter integer DEPTH_LOG2 = 9,
    parameter RAM_STYLE = "M20K"
) (
    input  wire              reset_n,

    input  wire              wr_clk,
    input  wire              wr_valid,
    output wire              wr_ready,
    input  wire [WIDTH-1:0]  wr_data,
    output reg  [DEPTH_LOG2:0] wr_free,

    input  wire              rd_clk,
    output reg               rd_valid,
    input  wire              rd_ready,
    output reg  [WIDTH-1:0]  rd_data,
    output reg  [DEPTH_LOG2:0] rd_written
);
    localparam integer DEPTH = 1 << DEPTH_LOG2;
    localparam integer P = DEPTH_LOG2 + 1;

    function automatic [P-1:0] bin2gray(input [P-1:0] b);
        bin2gray = b ^ (b >> 1);
    endfunction
    function automatic [P-1:0] gray2bin(input [P-1:0] g);
        integer i;
        begin
            gray2bin[P-1] = g[P-1];
            for (i = P - 2; i >= 0; i = i - 1)
                gray2bin[i] = gray2bin[i + 1] ^ g[i];
        end
    endfunction

    (* ramstyle = RAM_STYLE *) reg [WIDTH-1:0] mem [0:DEPTH-1];

    // ---------------- reset release per domain ----------------
    (* async_reg = "true" *) reg wr_rst1, wr_rst2;
    (* async_reg = "true" *) reg rd_rst1, rd_rst2;
    always @(posedge wr_clk or negedge reset_n)
        if (!reset_n) begin wr_rst1 <= 1'b0; wr_rst2 <= 1'b0; end
        else begin wr_rst1 <= 1'b1; wr_rst2 <= wr_rst1; end
    always @(posedge rd_clk or negedge reset_n)
        if (!reset_n) begin rd_rst1 <= 1'b0; rd_rst2 <= 1'b0; end
        else begin rd_rst1 <= 1'b1; rd_rst2 <= rd_rst1; end

    // ---------------- write side ----------------
    // The Gray pointer is the only word that crosses. Its top bit equals the
    // binary pointer's, and synthesis would otherwise merge the two, moving
    // that bit's launch outside the -from *wptr_gray[*] crossing constraints.
    reg [P-1:0] wptr;
    (* preserve *) reg [P-1:0] wptr_gray;
    (* async_reg = "true" *) reg [P-1:0] rptr_gray_w1, rptr_gray_w2;
    reg wfull;
    wire wpush = wr_valid && !wfull;
    wire [P-1:0] wptr_next = wptr + 1'b1;
    wire [P-1:0] wptr_gray_next = bin2gray(wptr_next);
    wire [P-1:0] full_mark = {~rptr_gray_w2[P-1:P-2], rptr_gray_w2[P-3:0]};
    assign wr_ready = !wfull;

    always @(posedge wr_clk)
        if (wpush) mem[wptr[DEPTH_LOG2-1:0]] <= wr_data;

    always @(posedge wr_clk or negedge wr_rst2) begin
        if (!wr_rst2) begin
            wptr <= {P{1'b0}};
            wptr_gray <= {P{1'b0}};
            rptr_gray_w1 <= {P{1'b0}};
            rptr_gray_w2 <= {P{1'b0}};
            wfull <= 1'b1;               // closed until released
            wr_free <= {(DEPTH_LOG2+1){1'b0}};
        end else begin
            rptr_gray_w1 <= rptr_gray;
            rptr_gray_w2 <= rptr_gray_w1;
            if (wpush) begin
                wptr <= wptr_next;
                wptr_gray <= wptr_gray_next;
                wfull <= wptr_gray_next == full_mark;
                wr_free <= (DEPTH_LOG2+1)'(DEPTH) - (wptr_next - gray2bin(rptr_gray_w2));
            end else begin
                wfull <= wptr_gray == full_mark;
                wr_free <= (DEPTH_LOG2+1)'(DEPTH) - (wptr - gray2bin(rptr_gray_w2));
            end
        end
    end

    // ---------------- read side ----------------
    reg [P-1:0] rptr;
    (* preserve *) reg [P-1:0] rptr_gray;  // kept apart from rptr, as wptr_gray
    (* async_reg = "true" *) reg [P-1:0] wptr_gray_r1, wptr_gray_r2;
    reg [WIDTH-1:0] ram_q;
    reg ram_valid;
    // rempty is a register, so the RAM read enable (fetch) is one LUT from
    // flops; wide instances fan it out to every M20K of the word (read_fifo,
    // 13 blocks at 400 MHz: rptr_gray -> compare -> enable failed by 0.137 ns
    // in fit BRxheS). It compares the next read pointer with the current
    // synchronized write pointer, so it can say empty for one cycle after an
    // entry becomes visible (latency only, never a read of an empty FIFO:
    // wptr_gray_r2 only moves forward, and rptr never passes it).
    reg rempty;
    wire move_out = ram_valid && (!rd_valid || rd_ready);
    wire fetch = !rempty && (!ram_valid || move_out);
    wire [P-1:0] rptr_gray_next = fetch ? bin2gray(rptr + 1'b1) : rptr_gray;

    always @(posedge rd_clk)
        if (fetch) ram_q <= mem[rptr[DEPTH_LOG2-1:0]];

    always @(posedge rd_clk or negedge rd_rst2) begin
        if (!rd_rst2) begin
            rptr <= {P{1'b0}};
            rptr_gray <= {P{1'b0}};
            wptr_gray_r1 <= {P{1'b0}};
            wptr_gray_r2 <= {P{1'b0}};
            ram_valid <= 1'b0;
            rd_valid <= 1'b0;
            rd_written <= {P{1'b0}};
            rempty <= 1'b1;
        end else begin
            wptr_gray_r1 <= wptr_gray;
            wptr_gray_r2 <= wptr_gray_r1;
            rempty <= rptr_gray_next == wptr_gray_r2;
            rd_written <= gray2bin(wptr_gray_r2);
            if (fetch) begin
                rptr <= rptr + 1'b1;
                rptr_gray <= rptr_gray_next;
                ram_valid <= 1'b1;
            end else if (move_out) begin
                ram_valid <= 1'b0;
            end
            if (move_out)
                rd_valid <= 1'b1;
            else if (rd_ready)
                rd_valid <= 1'b0;
        end
    end
    always @(posedge rd_clk)
        if (move_out) rd_data <= ram_q;

    // synthesis translate_off
    initial begin
        if (DEPTH_LOG2 < 2) $fatal(1, "async_fifo DEPTH_LOG2 must be at least 2");
    end
    // synthesis translate_on
endmodule

`default_nettype wire

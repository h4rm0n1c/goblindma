`default_nettype none
// Mirror a slowly changing control word into an unrelated clock domain as one
// coherent value (toggle request/acknowledge, bundled data). The destination
// never sees a mix of old and new bits. A source change made while a transfer
// is in flight is sent after the acknowledgement; intermediate values may be
// skipped, the final value always arrives.
//
// Both resets must assert together (derive them from one asynchronous reset);
// each is released synchronously in its own domain. destination_word resets to
// zero, matching the source's initial held value.
//
// pending is high from a source change until the destination has captured it
// and the acknowledgement has returned. Integration must keep the held word's
// physical delay below one destination period (see build-catapult-diag.sh).
module word_mirror_cdc #(
    parameter integer WIDTH = 21
) (
    input  wire             source_clk,
    input  wire             source_reset_n,
    input  wire [WIDTH-1:0] source_word,
    output wire             source_pending,
    input  wire             destination_clk,
    input  wire             destination_reset_n,
    output reg  [WIDTH-1:0] destination_word
);
    initial if (WIDTH < 1) $fatal(1, "invalid word_mirror_cdc width");
    (* preserve *) reg [WIDTH-1:0] held_word;
    reg request_toggle;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS; -name DONT_MERGE_REGISTER ON; -name PRESERVE_REGISTER ON" *)
    reg acknowledgment_sync1, acknowledgment_sync2;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS; -name DONT_MERGE_REGISTER ON; -name PRESERVE_REGISTER ON" *)
    reg request_sync1, request_sync2;
    reg acknowledgment_toggle;

    wire source_idle = acknowledgment_sync2 == request_toggle;
    // Registered change detect. For a wide word the compare is a deep tree,
    // and it gated every held_word enable: GoblinDMA's 1,385-bit status
    // mirror failed 200 MHz there with 7-8 levels. Chunk flags split the wide comparison; the reduction of
    // their registered results is one cycle old, which is safe: after a
    // load, source_idle stays low for at least the acknowledgement's two
    // synchroniser stages, so the first load decision after it uses a
    // compare against the new held_word. A source change still always
    // arrives; one wasted transfer of an unchanged value is possible and
    // harmless.
    localparam integer CHANGE_CHUNK = 32;
    localparam integer CHANGE_COUNT = (WIDTH + CHANGE_CHUNK - 1) / CHANGE_CHUNK;
    reg [CHANGE_COUNT-1:0] change_chunks;
    genvar chunk;
    generate for (chunk = 0; chunk < CHANGE_COUNT; chunk = chunk + 1) begin : g_change
        localparam integer BASE = chunk * CHANGE_CHUNK;
        localparam integer BITS = (WIDTH - BASE < CHANGE_CHUNK) ? WIDTH - BASE : CHANGE_CHUNK;
        always @(posedge source_clk or negedge source_reset_n)
            if (!source_reset_n) change_chunks[chunk] <= 1'b0;
            else change_chunks[chunk] <= source_word[BASE +: BITS] != held_word[BASE +: BITS];
    end endgenerate
    wire source_changed = |change_chunks;
    assign source_pending = !source_idle || source_changed || (source_word != held_word);

    always @(posedge source_clk or negedge source_reset_n) begin
        if (!source_reset_n) begin
            held_word <= {WIDTH{1'b0}};
            request_toggle <= 1'b0;
            acknowledgment_sync1 <= 1'b0;
            acknowledgment_sync2 <= 1'b0;
        end else begin
            acknowledgment_sync1 <= acknowledgment_toggle;
            acknowledgment_sync2 <= acknowledgment_sync1;
            if (source_idle && source_changed) begin
                held_word <= source_word;
                request_toggle <= ~request_toggle;
            end
        end
    end

    always @(posedge destination_clk or negedge destination_reset_n) begin
        if (!destination_reset_n) begin
            request_sync1 <= 1'b0;
            request_sync2 <= 1'b0;
            acknowledgment_toggle <= 1'b0;
            destination_word <= {WIDTH{1'b0}};
        end else begin
            request_sync1 <= request_toggle;
            request_sync2 <= request_sync1;
            if (request_sync2 != acknowledgment_toggle) begin
                destination_word <= held_word;
                acknowledgment_toggle <= request_sync2;
            end
        end
    end
endmodule

`default_nettype wire

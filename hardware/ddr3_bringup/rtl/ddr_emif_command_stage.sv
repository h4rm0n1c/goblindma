`timescale 1ns/1ps
`default_nettype none

// Registered command stage in front of the EMIF Avalon user port (AFI clock).
// See docs/DDR_LINE_FABRIC.md.
//
// The UniPHY controller's waitrequest is combinational and its command inputs
// feed more controller logic, so any command logic of ours, and anything our
// logic enables from waitrequest, shares one clock with the controller's own
// paths. Builds dJwMgh..FruxFy met timing on afi_clk by 0.025..0.166 ns with
// a different control signal limiting each time. This stage cuts both
// directions at the port:
//   - EMIF side: read/write/address/data/byteenable come from registers
//     through a 2:1 entry select (rd_ptr is a register);
//   - upstream side: in_waitrequest is a register (stage full);
//   - EMIF waitrequest only reaches the occupancy and pointer flops.
// The entry data registers load whenever the stage is not full (the slot at
// wr_ptr is free then), so their enable never depends on upstream valid or on
// EMIF waitrequest; a push only advances wr_ptr and the occupancy.
//
// Two entries keep one command per clock while the EMIF accepts (occupancy
// stays at one) and absorb one command when it stalls. Order is preserved, so
// Avalon semantics hold: a command accepted here is committed in order, as it
// was when accepted by the EMIF directly. `empty` joins the fast path's drain
// condition. Cost: one AFI clock on each command.
module ddr_emif_command_stage #(
    parameter integer ADDR_WIDTH = 26
) (
    input  wire                  clk,
    input  wire                  reset_n,

    input  wire                  in_read,
    input  wire                  in_write,
    input  wire [ADDR_WIDTH-1:0] in_address,
    input  wire [511:0]          in_writedata,
    input  wire [63:0]           in_byteenable,
    output wire                  in_waitrequest,

    output wire                  out_read,
    output wire                  out_write,
    output wire [ADDR_WIDTH-1:0] out_address,
    output wire [511:0]          out_writedata,
    output wire [63:0]           out_byteenable,
    input  wire                  out_waitrequest,

    output wire                  empty
);
    reg                  full, nonempty;
    reg  [1:0]           count;
    reg                  wr_ptr, rd_ptr;
    // Registers, not an MLAB: the outputs must come straight from flops.
    (* ramstyle = "logic" *) reg [1:0]            e_cmd [0:1];   // {read, write}
    (* ramstyle = "logic" *) reg [ADDR_WIDTH-1:0] e_address [0:1];
    (* ramstyle = "logic" *) reg [511:0]          e_data [0:1];
    (* ramstyle = "logic" *) reg [63:0]           e_be [0:1];

    wire push = (in_read || in_write) && !full;
    wire pop = nonempty && !out_waitrequest;
    wire [1:0] next_count = count + {1'b0, push} - {1'b0, pop};

    always @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            full <= 1'b0; nonempty <= 1'b0; count <= 2'd0;
            wr_ptr <= 1'b0; rd_ptr <= 1'b0;
        end else begin
            count <= next_count;
            full <= next_count == 2'd2;
            nonempty <= next_count != 2'd0;
            if (push) wr_ptr <= !wr_ptr;
            if (pop) rd_ptr <= !rd_ptr;
        end
    end

    // Slot wr_ptr is free whenever the stage is not full.
    always @(posedge clk)
        if (!full) begin
            e_cmd[wr_ptr] <= {in_read, in_write};
            e_address[wr_ptr] <= in_address;
            e_data[wr_ptr] <= in_writedata;
            e_be[wr_ptr] <= in_byteenable;
        end

    assign in_waitrequest = full;
    assign out_read = nonempty && e_cmd[rd_ptr][1];
    assign out_write = nonempty && e_cmd[rd_ptr][0];
    assign out_address = e_address[rd_ptr];
    assign out_writedata = e_data[rd_ptr];
    assign out_byteenable = e_be[rd_ptr];
    assign empty = !nonempty;

    // synthesis translate_off
    always @(posedge clk) if (reset_n) begin
        if (count == 2'd3)
            $fatal(1, "ddr_emif_command_stage: occupancy overflow");
        if (full != (count == 2'd2) || nonempty != (count != 2'd0))
            $fatal(1, "ddr_emif_command_stage: occupancy flags disagree");
        if (in_read && in_write)
            $fatal(1, "ddr_emif_command_stage: read and write together");
    end
    // synthesis translate_on
endmodule

`default_nettype wire

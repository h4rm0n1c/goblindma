`default_nettype none
`timescale 1ns/1ps
// tl_cfg sampler for the video DMA edge (250 MHz, HIP clock).
//
// The HIP rotates tl_cfg_add through its 16 indices and drives the matching
// word on tl_cfg_ctl. A word is taken only when the index has been stable for
// two cycles (docs/GOBLINDMA_REVIEW.md 2.8; INFERRED safe rule). Field
// positions: Intel altpcierd_tl_cfg_sample.v:134-147 (CONFIRMED) and RIFFA
// altera.vh (community):
//   index 0  [31:16] Device Control: MRRS [30:28], MPS [23:21]
//   index 3  [15:0]  Command: Bus Master Enable [10]
//   index D  [0]     MSI enable
//   index F  [12:0]  {bus, device}
// The HIP output is registered before any decode.
module goblindma_edge_cfg (
    input  wire        clk,
    input  wire        rst_n,
    input  wire [3:0]  tl_cfg_add,
    input  wire [31:0] tl_cfg_ctl,
    output reg  [12:0] busdev,
    output reg  [2:0]  mps,
    output reg  [2:0]  mrrs,
    output reg         bme,
    output reg         msi_enable
);
    reg [3:0] add_q1, add_q2;
    reg [31:0] ctl_q1;

    always @(posedge clk) begin
        add_q1 <= tl_cfg_add;
        add_q2 <= add_q1;
        ctl_q1 <= tl_cfg_ctl;
    end

    wire stable = add_q1 == add_q2;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busdev <= 13'd0;
            mps <= 3'd0;           // 128 B until the host says otherwise
            mrrs <= 3'd0;
            bme <= 1'b0;
            msi_enable <= 1'b0;
        end else if (stable) begin
            case (add_q1)
                4'h0: begin mps <= ctl_q1[23:21]; mrrs <= ctl_q1[30:28]; end
                4'h3: bme <= ctl_q1[10];
                4'hd: msi_enable <= ctl_q1[0];
                4'hf: busdev <= ctl_q1[12:0];
                default: ;
            endcase
        end
    end
endmodule
`default_nettype wire

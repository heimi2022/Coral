// FIR-WS: each group consumes DP_SIZE rows. K tails use act_top_valid_i.
module pe_array #(
    parameter int MAX_ELEM_WIDTH = 8,
    parameter int PE_ACC_WIDTH   = 21,
    parameter int TILE_COLS      = 32,
    parameter int TILE_ROWS      = 32,
    parameter int DP_SIZE        = 4
) (
    input  logic clk,
    input  logic rst_n,
    input  logic load_weight_ping_i,
    input  logic load_weight_pong_i,
    input  logic weight_bank_sel_i,
    input  logic [TILE_ROWS*MAX_ELEM_WIDTH-1:0] weight_tile_i,
    input  logic [TILE_COLS-1:0] psum_top_valid_i,
    input  logic [TILE_COLS-1:0] act_top_valid_i,
    input  logic [TILE_COLS*MAX_ELEM_WIDTH-1:0] act_top_i,

    output logic psum_valid_o,
    output logic psum_pre_valid_o,
    output logic psum_pre2_valid_o,
    output logic [TILE_COLS*PE_ACC_WIDTH-1:0] psum_bottom_o
);
    localparam int GROUP_NUM   = TILE_ROWS / DP_SIZE;
    localparam int DATA_WIDTH  = DP_SIZE * MAX_ELEM_WIDTH;
    localparam int ACT_WIDTH   = TILE_COLS * MAX_ELEM_WIDTH;
    localparam int PSUM_WIDTH  = TILE_COLS * PE_ACC_WIDTH;
    localparam int CROSS_WIDTH = (TILE_COLS-1) * MAX_ELEM_WIDTH;

    // Boundary g feeds group g. Boundary GROUP_NUM is the array output.
    wire [ACT_WIDTH-1:0]   act          [0:GROUP_NUM];
    wire [TILE_COLS-1:0]   act_valid    [0:GROUP_NUM];
    wire [PSUM_WIDTH-1:0]  psum         [0:GROUP_NUM];
    wire [TILE_COLS-1:0]   psum_valid   [0:GROUP_NUM];
    wire                   bank_sel     [0:GROUP_NUM];
    wire [CROSS_WIDTH-1:0] weight_cross [0:GROUP_NUM-1];

    assign act[0]        = act_top_i;
    assign act_valid[0]  = act_top_valid_i;
    assign psum[0]       = '0;
    assign psum_valid[0] = psum_top_valid_i;
    assign bank_sel[0]   = weight_bank_sel_i;

    for (genvar g = 0; g < GROUP_NUM; g++) begin : gen_group
        // Weight shifts up by one row per column, wrapping across the full tile.
        localparam int NEXT = (g + 1) % GROUP_NUM;
        pe_group #(
            .TILE_COLS  (TILE_COLS),
            .DP_SIZE    (DP_SIZE),
            .DATA_WIDTH (DATA_WIDTH),
            .ACC_WIDTH  (PE_ACC_WIDTH)
        ) u_group (
            .clk                (clk),
            .rst_n              (rst_n),
            .load_weight_ping_i (load_weight_ping_i),
            .load_weight_pong_i (load_weight_pong_i),
            .weight_bank_sel_i  (bank_sel[g]),
            .weight_bank_sel_o  (bank_sel[g+1]),
            .weight_left_i      (weight_tile_i[g*DATA_WIDTH +: DATA_WIDTH]),
            .weight_cross_i     (weight_cross[NEXT]),
            .weight_cross_o     (weight_cross[g]),
            .act_i              (act[g]),
            .act_o              (act[g+1]),
            .act_valid_i        (act_valid[g]),
            .act_valid_o        (act_valid[g+1]),
            .psum_i             (psum[g]),
            .psum_o             (psum[g+1]),
            .psum_valid_i       (psum_valid[g]),
            .psum_valid_o       (psum_valid[g+1])
        );
    end

    // Valid columns form a prefix, so column zero marks each transaction.
    assign psum_bottom_o    = psum[GROUP_NUM];
    assign psum_valid_o     = psum_valid[GROUP_NUM][0];
    assign psum_pre_valid_o = psum_valid[GROUP_NUM-1][0];
    if (GROUP_NUM >= 2) begin : gen_pre2
        assign psum_pre2_valid_o = psum_valid[GROUP_NUM-2][0];
    end else begin : gen_no_pre2
        // A one-stage array cannot announce a transaction two clocks early.
        assign psum_pre2_valid_o = 1'b0;
    end
endmodule

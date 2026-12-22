// 每组包含 DP_SIZE 个逻辑行，第 0 列和第 0 路均在低位。
module pe_group #(
    parameter int TILE_COLS  = 32,
    parameter int DATA_WIDTH = 32,
    parameter int ACC_WIDTH  = 21,
    parameter int DP_SIZE    = 4,
    localparam int ELEM_WIDTH = DATA_WIDTH / DP_SIZE,
    localparam int ACT_WIDTH  = TILE_COLS * ELEM_WIDTH,
    localparam int CROSS_WIDTH = (TILE_COLS-1) * ELEM_WIDTH
) (
    input  logic clk,
    input  logic rst_n,

    input  logic load_weight_ping_i,
    input  logic load_weight_pong_i,
    input  logic weight_bank_sel_i,
    output logic weight_bank_sel_o,
    input  logic [DATA_WIDTH-1:0] weight_left_i,
    input  logic [CROSS_WIDTH-1:0] weight_cross_i,
    output logic [CROSS_WIDTH-1:0] weight_cross_o,

    input  logic [ACT_WIDTH-1:0] act_i,
    output logic [ACT_WIDTH-1:0] act_o,
    input  logic [TILE_COLS-1:0] act_valid_i,
    output logic [TILE_COLS-1:0] act_valid_o,

    input  logic [TILE_COLS*ACC_WIDTH-1:0] psum_i,
    output logic [TILE_COLS*ACC_WIDTH-1:0] psum_o,
    input  logic [TILE_COLS-1:0] psum_valid_i,
    output logic [TILE_COLS-1:0] psum_valid_o
);
    localparam int DIGITS = ELEM_WIDTH / 2;
    localparam int GROUP_BITS = TILE_COLS * DIGITS;
    localparam int DOT_BITS = DP_SIZE * DIGITS;

    // 每个激活只编码一次，逐字节屏蔽无效输入，与各列的 PSUM 有效位无关。
    wire [GROUP_BITS-1:0] one, two, neg;
    for (genvar k = 0; k < TILE_COLS; k++) begin : gen_enc
        wire [ELEM_WIDTH-1:0] act_operand;
        assign act_operand = act_valid_i[k] ? act_i[k*ELEM_WIDTH +: ELEM_WIDTH] : '0;
        booth_encoder #(.ELEM_WIDTH(ELEM_WIDTH)) u_enc (
            .act_i     (act_operand),
            .overlap_i (1'b0),
            .one_o     (one[k*DIGITS +: DIGITS]),
            .two_o     (two[k*DIGITS +: DIGITS]),
            .neg_o     (neg[k*DIGITS +: DIGITS])
        );
    end

    // 末尾各列的窗口从第 0 列回绕，直接复用低位编码。
    wire [GROUP_BITS+DOT_BITS-1:0] one_ext, two_ext, neg_ext;
    assign one_ext = {one[DOT_BITS-1:0], one};
    assign two_ext = {two[DOT_BITS-1:0], two};
    assign neg_ext = {neg[DOT_BITS-1:0], neg};

    // 组间仍传递原始激活和有效位，每拍循环移位 DP_SIZE 个元素。
    logic [ACT_WIDTH+DATA_WIDTH-1:0] act_ext;
    logic [TILE_COLS+DP_SIZE-1:0] valid_ext;
    assign act_ext   = {act_i[DATA_WIDTH-1:0], act_i};
    assign valid_ext = {act_valid_i[DP_SIZE-1:0], act_valid_i};

    always_ff @(posedge clk) begin
        if (|act_valid_i)
            act_o <= act_ext[DATA_WIDTH +: ACT_WIDTH];
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            act_valid_o       <= '0;
            psum_valid_o      <= '0;
            weight_bank_sel_o <= 1'b0;
        end else begin
            act_valid_o       <= valid_ext[DP_SIZE +: TILE_COLS];
            psum_valid_o      <= psum_valid_i;
            weight_bank_sel_o <= weight_bank_sel_i;
        end
    end

    logic [DATA_WIDTH-1:0] weight_out [0:TILE_COLS-1];
    for (genvar c = 0; c < TILE_COLS; c++) begin : gen_col
        logic [DATA_WIDTH-1:0] weight_in;
        if (c == 0) begin : gen_left
            assign weight_in = weight_left_i;
        end else begin : gen_shift
            // 从下一组接收第 0 路权重，本组第 0 路传给上一组的下一列。
            if (DP_SIZE == 1) begin : gen_cross_only
                assign weight_in = weight_cross_i[(c-1)*ELEM_WIDTH +: ELEM_WIDTH];
            end else begin : gen_local_shift
                assign weight_in = {weight_cross_i[(c-1)*ELEM_WIDTH +: ELEM_WIDTH],
                                    weight_out[c-1][DATA_WIDTH-1:ELEM_WIDTH]};
            end
            assign weight_cross_o[(c-1)*ELEM_WIDTH +: ELEM_WIDTH] =
                weight_out[c-1][ELEM_WIDTH-1:0];
        end

        pe_dot #(
            .DP_SIZE    (DP_SIZE),
            .DATA_WIDTH (DATA_WIDTH),
            .ACC_WIDTH  (ACC_WIDTH)
        ) u_dot (
            .clk                (clk),
            .load_weight_ping_i (load_weight_ping_i),
            .load_weight_pong_i (load_weight_pong_i),
            .weight_bank_sel_i  (weight_bank_sel_i),
            .weight_i           (weight_in),
            .weight_o           (weight_out[c]),
            .booth_one_i        (one_ext[c*DIGITS +: DOT_BITS]),
            .booth_two_i        (two_ext[c*DIGITS +: DOT_BITS]),
            .booth_neg_i        (neg_ext[c*DIGITS +: DOT_BITS]),
            .psum_valid_i       (psum_valid_i[c]),
            .psum_i             (psum_i[c*ACC_WIDTH +: ACC_WIDTH]),
            .psum_o             (psum_o[c*ACC_WIDTH +: ACC_WIDTH])
        );
    end
endmodule

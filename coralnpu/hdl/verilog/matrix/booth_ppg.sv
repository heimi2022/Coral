// 为一路有符号 Radix-4 乘法生成对齐的无符号部分积行。
// 各行之和 + neg_last_o × 2**(ELEM_WIDTH-2) = A*W + 2**ROW_WIDTH。
// 融合累加时，每路需减去一次固定偏差 2**ROW_WIDTH。
module booth_ppg #(
    parameter int ELEM_WIDTH = 8,
    localparam int DIGITS = ELEM_WIDTH / 2,
    localparam int ROW_WIDTH = 2 * ELEM_WIDTH
) (
    input  logic [ELEM_WIDTH-1:0] weight_i,
    input  logic psum_valid_i,
    input  logic [DIGITS-1:0] one_i,
    input  logic [DIGITS-1:0] two_i,
    input  logic [DIGITS-1:0] neg_i,
    output logic [DIGITS-1:0][ROW_WIDTH-1:0] pp_o,
    output logic neg_last_o
);
    // 本列无效时关闭倍数选择、取反和加一修正，保留固定符号补偿。
    wire [DIGITS-1:0] one, two, neg;
    assign one = psum_valid_i ? one_i : '0;
    assign two = psum_valid_i ? two_i : '0;
    assign neg = psum_valid_i ? neg_i : '0;

    for (genvar i = 0; i < DIGITS; i++) begin : gen_pp
        logic [ELEM_WIDTH-1:0] w_xor;
        logic [ELEM_WIDTH:0] w1, w2, pp;
        logic s;
        // 先按当前 Booth 位取反，再由一倍和两倍路径共用结果。
        assign w_xor = weight_i ^ {ELEM_WIDTH{neg[i]}};
        assign w1 = {w_xor[ELEM_WIDTH-1], w_xor};
        // 两倍路径左移补入的 0 也要参与取反，加一仍由修正位完成。
        assign w2 = {w_xor, neg[i]};
        assign pp = (one[i] ? w1 : '0) | (two[i] ? w2 : '0);
        assign s = pp[ELEM_WIDTH];

        if (i == 0) begin : gen_first
            // 首行用 {~s, s, s} 代替高位符号扩展。
            assign pp_o[i] = {~s, s, pp};
        end else begin : gen_rest
            // 其余行高位用 {1, ~s}，第 2*(i-1) 位放入上一行的加一修正位。
            assign pp_o[i] = {1'b1, ~s, pp[ELEM_WIDTH-1:0], 1'b0, neg[i-1]}
                             << (2*(i-1));
        end
    end

    assign neg_last_o = neg[DIGITS-1];
endmodule

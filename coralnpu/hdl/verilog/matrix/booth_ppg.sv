// 为一路有符号 Radix-4 乘法生成对齐的无符号部分积行。
// 各行之和 + neg_last_o × 2**(ELEM_WIDTH-2) = A*W + 2**ROW_WIDTH。
// 融合累加时，每路需减去一次固定偏差 2**ROW_WIDTH。
module booth_ppg #(
    parameter int ELEM_WIDTH = 8,
    localparam int DIGITS = ELEM_WIDTH / 2,
    localparam int ROW_WIDTH = 2 * ELEM_WIDTH
) (
    input  logic [ELEM_WIDTH-1:0] weight_i,
    input  logic [DIGITS-1:0] one_i,
    input  logic [DIGITS-1:0] two_i,
    input  logic [DIGITS-1:0] neg_i,
    output logic [DIGITS-1:0][ROW_WIDTH-1:0] pp_o,
    output logic neg_last_o
);
    logic [ELEM_WIDTH:0] w1, w2;
    assign w1 = {weight_i[ELEM_WIDTH-1], weight_i};
    assign w2 = {weight_i, 1'b0};

    for (genvar i = 0; i < DIGITS; i++) begin : gen_pp
        logic [ELEM_WIDTH:0] selected, pp;
        logic s;
        assign selected = (one_i[i] ? w1 : '0) | (two_i[i] ? w2 : '0);
        assign pp = selected ^ {(ELEM_WIDTH+1){neg_i[i]}};
        assign s = pp[ELEM_WIDTH];

        if (i == 0) begin : gen_first
            // 首行用 {~s, s, s} 代替高位符号扩展。
            assign pp_o[i] = {~s, s, pp};
        end else begin : gen_rest
            // 其余行高位用 {1, ~s}，第 2*(i-1) 位放入上一行的加一修正位。
            assign pp_o[i] = {1'b1, ~s, pp[ELEM_WIDTH-1:0], 1'b0, neg_i[i-1]}
                             << (2*(i-1));
        end
    end

    assign neg_last_o = neg_i[DIGITS-1];
endmodule

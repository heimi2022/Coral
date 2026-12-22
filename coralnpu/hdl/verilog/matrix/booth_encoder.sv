// 对整个激活或其中一段做 Radix-4 Booth 编码，ELEM_WIDTH 为不小于 2 的偶数。
// 第 i 组控制部分积选择 0、±W 或 ±2W，部分积左移 2*i 位。
module booth_encoder #(
    parameter int ELEM_WIDTH = 8,
    localparam int DIGITS = ELEM_WIDTH / 2
) (
    input  logic [ELEM_WIDTH-1:0] act_i,
    input  logic overlap_i,
    output logic [DIGITS-1:0] one_o,
    output logic [DIGITS-1:0] two_o,
    output logic [DIGITS-1:0] neg_o
);
    logic [ELEM_WIDTH:0] act_ext;
    // 每个独立元素的最低段接 0，其余段接相邻低位段的最高位。
    assign act_ext = {act_i, overlap_i};

    for (genvar i = 0; i < DIGITS; i++) begin : gen_digit
        logic [2:0] x;
        // x = {A[2i+1], A[2i], A[2i-1]}，编码值为 -2*x[2] + x[1] + x[0]。
        assign x = act_ext[2*i +: 3];
        // 低两位不同选一倍；低两位相同且最高位与它们不同选两倍。
        assign one_o[i] = x[1] ^ x[0];
        assign two_o[i] = ~one_o[i] & (x[2] ^ x[1]);
        // 111 编码为零，不能触发部分积取反和加一修正。
        assign neg_o[i] = x[2] & (one_o[i] | two_o[i]);
    end
endmodule

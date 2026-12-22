// 组合逻辑 3:2 压缩树，NUM_INPUTS >= 2。
// carry 已左移对齐，外部直接计算 sum + carry，结果按 WIDTH 位截断。
module csa_tree #(
    parameter int WIDTH      = 21,
    parameter int NUM_INPUTS = 19
) (
    input  logic [WIDTH-1:0] operands [0:NUM_INPUTS-1],
    output logic [WIDTH-1:0] sum,
    output logic [WIDTH-1:0] carry
);
    // 每三个操作数压缩为两个，每层减少 floor(n/3) 个操作数。
    function automatic int count_levels(input int n);
        int levels;
        begin
            levels = 0;
            while (n > 2) begin
                n = n - n/3;
                levels = levels + 1;
            end
            count_levels = levels;
        end
    endfunction

    function automatic int rows_at(input int level);
        int n;
        begin
            n = NUM_INPUTS;
            for (int i = 0; i < level; i++)
                n = n - n/3;
            rows_at = n;
        end
    endfunction

    localparam int LEVELS = count_levels(NUM_INPUTS);
    wire [WIDTH-1:0] stage [0:LEVELS][0:NUM_INPUTS-1];

    for (genvar i = 0; i < NUM_INPUTS; i++) begin : gen_input
        assign stage[0][i] = operands[i];
    end

    for (genvar l = 0; l < LEVELS; l++) begin : gen_level
        localparam int ROWS = rows_at(l);
        localparam int CSAS = ROWS / 3;

        for (genvar j = 0; j < CSAS; j++) begin : gen_csa
            wire [WIDTH-1:0] x, y, z;
            assign x = stage[l][3*j];
            assign y = stage[l][3*j+1];
            assign z = stage[l][3*j+2];

            // 各位并行求和，进位只送到下一层的高一位。
            assign stage[l+1][2*j]   = x ^ y ^ z;
            assign stage[l+1][2*j+1] = ((x & y) | (x & z) | (y & z)) << 1;
        end

        // 不足三个的剩余操作数直接旁路到下一层。
        for (genvar j = 0; j < ROWS % 3; j++) begin : gen_bypass
            assign stage[l+1][2*CSAS+j] = stage[l][3*CSAS+j];
        end
    end

    assign sum   = stage[LEVELS][0];
    assign carry = stage[LEVELS][1];
endmodule

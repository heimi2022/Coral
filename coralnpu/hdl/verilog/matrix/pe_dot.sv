// V3：各路使用组内共享的 Booth 编码，部分积与输入 PSUM 共用一棵压缩树。
// 第 0 路占最低位，psum_valid_i 控制本列操作数隔离和结果写入。
module pe_dot #(
    parameter int DATA_WIDTH = 32,
    parameter int ACC_WIDTH  = 21,
    parameter int DP_SIZE    = 4
) (
    input  logic clk,
    input  logic load_weight_ping_i,
    input  logic load_weight_pong_i,
    input  logic weight_bank_sel_i,
    input  logic [DATA_WIDTH-1:0] weight_i,
    output logic [DATA_WIDTH-1:0] weight_o,
    input  logic [DATA_WIDTH/2-1:0] booth_one_i,
    input  logic [DATA_WIDTH/2-1:0] booth_two_i,
    input  logic [DATA_WIDTH/2-1:0] booth_neg_i,
    input  logic psum_valid_i,
    input  logic signed [ACC_WIDTH-1:0] psum_i,
    output logic signed [ACC_WIDTH-1:0] psum_o
);
    localparam int LANE_W = DATA_WIDTH / DP_SIZE;
    localparam int PROD_W = 2 * LANE_W;
    localparam int DIGITS = LANE_W / 2;
    localparam int NEG_POS = LANE_W - 2;
    localparam int NEG_FAS = DP_SIZE / 3;
    localparam int COR_ROWS = NEG_FAS + DP_SIZE % 3;
    localparam int PP_BASE = 1 + COR_ROWS;
    localparam int NUM_INPUTS = PP_BASE + DP_SIZE * DIGITS;

    // 每路 PPG 固定增加 2**PROD_W，包括激活被屏蔽的通道。
    // 在 ACC_WIDTH 位内统一抵消偏差，INT8、DP4、21 位时为 21'h1C0000。
    localparam logic [ACC_WIDTH-1:0] SIGN_CORR = -(DP_SIZE << PROD_W);

    logic [DATA_WIDTH-1:0] weight_ping, weight_pong, weight_sel;
    wire [DP_SIZE-1:0] neg_last;
    wire [ACC_WIDTH-1:0] operands [0:NUM_INPUTS-1];
    wire [ACC_WIDTH-1:0] csa_sum, csa_carry;
    logic signed [ACC_WIDTH-1:0] psum_next;

    // 双缓冲权重首次使用前由外部加载。
    always_ff @(posedge clk) begin
        if (load_weight_ping_i) weight_ping <= weight_i;
    end

    always_ff @(posedge clk) begin
        if (load_weight_pong_i) weight_pong <= weight_i;
    end

    // 转发正在加载的权重，计算使用的权重独立选择。
    assign weight_o   = load_weight_pong_i ? weight_pong : weight_ping;
    assign weight_sel = weight_bank_sel_i  ? weight_pong : weight_ping;

    // 仅屏蔽本列的 Booth 控制信号，连同取反和加一修正一起关闭。
    wire [DATA_WIDTH/2-1:0] one, two, neg;
    assign one = psum_valid_i ? booth_one_i : '0;
    assign two = psum_valid_i ? booth_two_i : '0;
    assign neg = psum_valid_i ? booth_neg_i : '0;

    for (genvar i = 0; i < DP_SIZE; i++) begin : gen_mul
        wire [DIGITS-1:0][PROD_W-1:0] pp;
        booth_ppg #(.ELEM_WIDTH(LANE_W)) u_ppg (
            .weight_i   (weight_sel[i*LANE_W +: LANE_W]),
            .one_i      (one[i*DIGITS +: DIGITS]),
            .two_i      (two[i*DIGITS +: DIGITS]),
            .neg_i      (neg[i*DIGITS +: DIGITS]),
            .pp_o       (pp),
            .neg_last_o (neg_last[i])
        );

        // 无符号部分积高位补零，统一补偿常数只放入首行的空闲高位。
        for (genvar j = 0; j < DIGITS; j++) begin : gen_row
            // 按 Booth 移位量分组，同一移位量的各路部分积连续排列。
            localparam int ROW = PP_BASE + j*DP_SIZE + i;
            localparam logic [ACC_WIDTH-1:0] BIAS = (i == 0 && j == 0) ? SIGN_CORR : '0;
            assign operands[ROW] = pp[j] | BIAS;
        end
    end

    // PSUM 和修正行放在最前面，首层直接参与压缩。
    assign operands[0] = psum_i;
    // 三个同权重的末位修正用一个全加器压成相邻两位，共占一行。
    for (genvar i = 0; i < NEG_FAS; i++) begin : gen_neg_fa
        wire x, y, z, s, c;
        assign {z, y, x} = neg_last[3*i +: 3];
        assign s = x ^ y ^ z;
        assign c = (x & y) | (x & z) | (y & z);
        assign operands[1+i] = {c, s} << NEG_POS;
    end
    // 剩余修正位各占一行。DP4 时仅剩第 4 路的 Neg3。
    for (genvar i = 0; i < DP_SIZE % 3; i++) begin : gen_neg_tail
        assign operands[1+NEG_FAS+i] = neg_last[3*NEG_FAS+i] << NEG_POS;
    end

    csa_tree #(.WIDTH(ACC_WIDTH), .NUM_INPUTS(NUM_INPUTS)) u_csa (
        .operands (operands),
        .sum      (csa_sum),
        .carry    (csa_carry)
    );

    // 进位已对齐，最后只做一次进位传播加法。
    assign psum_next = csa_sum + csa_carry;

    always_ff @(posedge clk) begin
        if (psum_valid_i)
            psum_o <= psum_next;
    end
endmodule

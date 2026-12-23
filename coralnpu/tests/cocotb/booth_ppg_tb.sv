// 在仓库根目录执行以下命令
// iverilog -g2012 -s booth_ppg_tb -o /tmp/booth_ppg_tb \
//   coralnpu/hdl/verilog/matrix/booth_{encoder,ppg}.sv coralnpu/tests/cocotb/booth_ppg_tb.sv
// vvp /tmp/booth_ppg_tb
module booth_ppg_tb #(parameter int W = 8);
    localparam int DIGITS = W / 2;
    localparam int MIN_VAL = -(1 << (W-1));
    localparam int MAX_VAL = (1 << (W-1)) - 1;
    logic signed [W-1:0] act, weight;
    wire [DIGITS-1:0] one, two, neg;
    wire [DIGITS-1:0][2*W-1:0] rows;
    wire neg_last;
    logic psum_valid;
    logic [DIGITS-1:0][2*W-1:0] zero_rows;
    integer checks = 0;

    booth_encoder #(.ELEM_WIDTH(W)) enc (
        .act_i(act), .overlap_i(1'b0), .one_o(one), .two_o(two), .neg_o(neg)
    );

    // 用独立的 2 位编码单元重建整字编码，检查各段的重叠位。
    wire [DIGITS-1:0] one_seg, two_seg, neg_seg;
    wire [W:0] padded_act = {act, 1'b0};
    for (genvar i = 0; i < DIGITS; i++) begin : gen_seg
        booth_encoder #(.ELEM_WIDTH(2)) enc_seg (
            .act_i(act[2*i +: 2]), .overlap_i(padded_act[2*i]),
            .one_o(one_seg[i]), .two_o(two_seg[i]), .neg_o(neg_seg[i])
        );
    end

    booth_ppg #(.ELEM_WIDTH(W)) ppg (
        .psum_valid_i(psum_valid), .weight_i(weight), .one_i(one), .two_i(two), .neg_i(neg),
        .pp_o(rows), .neg_last_o(neg_last)
    );

    task automatic check_pair(input logic signed [W-1:0] a, b);
        longint expected, actual;
        integer digit, decoded;
        act = a;
        weight = b;
        #1;
        if ({one_seg, two_seg, neg_seg} !== {one, two, neg})
            $fatal(1, "Segmented Booth encoding mismatch for A=%d", a);
        // 保留 2*W 位以外的进位，防止截断掩盖符号补偿错误。
        expected = a * b;
        actual = -(64'sd1 << (2*W));
        decoded = 0;
        for (int i = 0; i < DIGITS; i++) begin
            if ((one[i] && two[i]) || (neg[i] && !(one[i] || two[i])))
                $fatal(1, "Illegal digit at a=%d i=%0d", a, i);
            digit = one[i] + 2*two[i];
            if (neg[i]) digit = -digit;
            decoded = decoded + (digit <<< (2*i));
            actual = actual + rows[i];
        end
        actual = actual + (64'sd1 << (W-2)) * neg_last;
        if (decoded !== a || actual !== expected)
            $fatal(1, "A=%d decoded=%d W=%d got=%d expected=%d", a, decoded, b, actual, expected);
        checks++;
    endtask

    initial begin
        // 无效列即使收到未知输入，部分积行也应与零激活一致。
        psum_valid = 1;
        check_pair(0, 0);
        zero_rows = rows;
        psum_valid = 0;
        act = 'x;
        weight = 'x;
        #1;
        if (rows !== zero_rows || neg_last !== 1'b0)
            $fatal(1, "PPG isolation failed for W=%0d", W);
        psum_valid = 1;
        if (W <= 8) begin
            for (int a = MIN_VAL; a <= MAX_VAL; a++)
                for (int b = MIN_VAL; b <= MAX_VAL; b++)
                    check_pair(a, b);
        end else begin
            check_pair(MIN_VAL, MIN_VAL);
            check_pair(MIN_VAL, MAX_VAL);
            check_pair(MAX_VAL, MAX_VAL);
            check_pair(-2, MIN_VAL);
            check_pair(-1, MIN_VAL);
            check_pair(0, MIN_VAL);
            repeat (10000) check_pair($urandom, $urandom);
        end
        $display("PASS booth_encoder + booth_ppg INT%0d: %0d pairs", W, checks);
        $finish;
    end
endmodule

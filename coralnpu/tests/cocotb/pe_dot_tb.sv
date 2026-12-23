// 在仓库根目录执行以下命令
// iverilog -g2012 -s pe_dot_tb -o /tmp/pe_dot_tb \
//   coralnpu/hdl/verilog/matrix/{booth_encoder,booth_ppg,csa_tree,pe_dot}.sv coralnpu/tests/cocotb/pe_dot_tb.sv
// vvp /tmp/pe_dot_tb
module pe_dot_tb;
    logic clk = 0;
    logic load_weight_ping_i, load_weight_pong_i, weight_bank_sel_i, psum_valid_i;
    logic [31:0] act_i, weight_i, weight_o;
    logic [3:0] act_valid_i;
    logic signed [20:0] psum_i, psum_o;
    logic [31:0] bank [0:1];
    logic signed [20:0] expected;
    integer checks = 0;

    // 模拟组层送入的编码，期望值仍使用原始有符号字节独立计算。
    wire [15:0] booth_one_i, booth_two_i, booth_neg_i;
    for (genvar i = 0; i < 4; i++) begin : gen_enc
        booth_encoder #(.ELEM_WIDTH(8)) u_enc (
            .act_i     (act_valid_i[i] ? act_i[8*i +: 8] : 8'd0),
            .overlap_i (1'b0),
            .one_o     (booth_one_i[4*i +: 4]),
            .two_o     (booth_two_i[4*i +: 4]),
            .neg_o     (booth_neg_i[4*i +: 4])
        );
    end

    pe_dot dut (.*);
    always #5 clk = ~clk;

    // 直接检查 PPG 内部隔离后的控制信号，避免结果寄存器保持旧值掩盖隔离失效。
    for (genvar i = 0; i < 4; i++) begin : check_isolation
        always @(posedge clk) begin
            if (!psum_valid_i && {dut.gen_mul[i].u_ppg.one,
                                  dut.gen_mul[i].u_ppg.two,
                                  dut.gen_mul[i].u_ppg.neg} !== 12'b0)
                $fatal(1, "PPG isolation failed at step %0d lane %0d", checks, i);
        end
    end

    // load[0] 写 ping，load[1] 写 pong，时钟沿前检查转发数据。
    task automatic step(input logic [1:0] load, input logic sel, valid,
                        input logic [31:0] w, a, input logic signed [20:0] pin,
                        input logic [3:0] mask = 4'b1111);
        integer total, x, y;
        logic [31:0] active;
        {load_weight_pong_i, load_weight_ping_i} = load;
        weight_bank_sel_i = sel;
        psum_valid_i = valid;
        weight_i = w;
        act_i = a;
        act_valid_i = mask;
        psum_i = pin;
        #1;
        if (weight_o !== bank[load[1]] || psum_o !== expected)
            $fatal(1, "Pre-edge mismatch at step %0d", checks);
        active = bank[sel];
        if (valid && $isunknown(active))
            $fatal(1, "Uninitialized weight at step %0d", checks);
        total = pin;
        for (int i = 0; i < 4; i++) begin
            x = $signed(a[8*i +: 8]);
            y = $signed(active[8*i +: 8]);
            if (mask[i]) total = total + x*y;
        end
        if (valid) expected = total[20:0];
        if (load[0]) bank[0] = w;
        if (load[1]) bank[1] = w;
        @(posedge clk);
        #1;
        if (psum_o !== expected || weight_o !== bank[load[1]])
            $fatal(1, "step %0d mask=%b a=%h w=%h pin=%d got=%d expected=%d weight_o=%h expected=%h",
                   checks, mask, a, active, pin, psum_o, expected, weight_o, bank[load[1]]);
        checks++;
        @(negedge clk);
    endtask

    initial begin
        // Load ping before the first valid PSUM write.
        step(1, 1, 0, 32'h80808080, 0, 0);
        step(2, 0, 1, 32'h7f7f7f7f, 32'h80808080, 458752);  // +524288
        // 激活 -128 的最高 Booth 编码为 -2，被屏蔽后为 0。
        // 遍历四路末位修正的全部组合，同时覆盖 PSUM 正溢出回绕。
        for (int m = 0; m < 16; m++)
            step(0, 0, 1, 0, 32'h80808080, 21'shfffff, m[3:0]);
        step(1, 1, 1, 32'h01ff0280, 32'h80808080, -455168); // -520192
        step(0, 0, 1, 0, 32'h80007fff, -21);
        step(0, 1, 0, 0, 0, 0);
        step(0, 0, 1, 0, 0, -123);
        // Hold the previous result across bubbles, then use both banks.
        repeat (3) step(0, 1, 0, 0, '1, 42);
        step(0, 0, 1, 0, 32'h01020304, 0);
        step(0, 1, 1, 0, '1, 42);

        // Distinct contributions for each lane, including wraparound masks.
        for (int m = 0; m < 16; m++)
            step(0, 0, 1, 0, 32'h01020304, 123, m[3:0]);
        // Only masked activations may be unknown during a valid write.
        step(1, 1, 0, 32'h80ff0102, 0, 0);
        step(0, 0, 1, 0, 32'hff7fxxxx, -9, 4'b1100);
        step(0, 0, 1, 0, 'x, 321, 4'b0000);
        step(0, 0, 0, 0, 'x, -7, 4'b0000);
        // 激活有效但本列无效，未知编码也必须被隔离。
        step(0, 0, 0, 0, 'x, -7, 4'b1111);

        // Exhaust every signed byte pair in each lane, then mix unrelated lanes.
        for (int w = 0; w < 256; w++) begin
            step(1, 1, 0, {4{w[7:0]}}, 0, 0);
            for (int a = 0; a < 256; a++)
                step(0, 0, 1, 0, {4{a[7:0]}}, 0);
        end
        repeat (10000)
            step($urandom_range(2,0), $urandom, $urandom, $urandom, $urandom, $urandom, $urandom);
        $display("PASS pe_dot: %0d cycles", checks);
        $finish;
    end
endmodule

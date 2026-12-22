// 在仓库根目录执行，列数 16 可按需替换
// iverilog -g2012 -s pe_group_tb -Ppe_group_tb.TILE_COLS=16 -o /tmp/pe_group_tb \
//   coralnpu/hdl/verilog/matrix/{booth_encoder,booth_ppg,csa_tree,pe_dot,pe_group}.sv coralnpu/tests/cocotb/pe_group_tb.sv
// vvp /tmp/pe_group_tb
module pe_group_tb #(parameter int TILE_COLS = 16, ACC_WIDTH = 21);
    localparam int N = TILE_COLS;
    localparam int W = ACC_WIDTH;
    logic clk = 0, rst_n = 1;
    logic load_weight_ping_i, load_weight_pong_i;
    logic weight_bank_sel_i, weight_bank_sel_o;
    logic [31:0] weight_left_i;
    logic [(N-1)*8-1:0] weight_cross_i, weight_cross_o;
    logic [N*8-1:0] act_i, act_o;
    logic [N-1:0] act_valid_i, act_valid_o, psum_valid_i, psum_valid_o;
    logic [N*W-1:0] psum_i, psum_o;

    pe_group #(.TILE_COLS(N), .ACC_WIDTH(W)) dut (.*);
    always #5 clk = ~clk;

    // Model individual logical rows, with an independent external row below.
    logic signed [7:0] weights [0:1][0:3][0:N-1];
    logic signed [W-1:0] expected [0:N-1];
    logic [N*8-1:0] expected_act;
    integer cycles = 0;

    task automatic check_reset;
        #2 rst_n = 0;
        #1;
        if ({act_valid_o, psum_valid_o, weight_bank_sel_o} !== '0)
            $fatal(1, "Control reset failed");
        rst_n = 1;
    endtask

    // load = -1 for idle, 0 for ping, 1 for pong.
    task automatic step(input integer load, input logic sel,
                        input logic [N-1:0] k_mask, n_mask);
        integer total, a, w, idx;
        load_weight_ping_i = (load == 0);
        load_weight_pong_i = (load == 1);
        weight_bank_sel_i = sel;
        act_valid_i = k_mask;
        psum_valid_i = n_mask;
        weight_left_i = $urandom;
        for (int c = 0; c < N; c++) begin
            if (c < N-1) weight_cross_i[c*8 +: 8] = $urandom;
            act_i[c*8 +: 8] = k_mask[c] ? $urandom_range(255) : 8'hxx;
            psum_i[c*W +: W] = $urandom;
        end
        #1;
        for (int c = 0; c < N; c++) begin
            if (c < N-1 && weight_cross_o[c*8 +: 8] !== weights[load == 1][0][c])
                $fatal(1, "Cross output mismatch cycle=%0d col=%0d", cycles, c);
            if (n_mask[c]) begin
                total = $signed(psum_i[c*W +: W]);
                for (int r = 0; r < 4; r++) begin
                    idx = (c+r) % N;
                    a = $signed(act_i[idx*8 +: 8]);
                    w = weights[sel][r][c];
                    if (k_mask[idx]) total = total + a*w;
                end
                expected[c] = total[W-1:0];
            end
        end

        @(posedge clk);
        if (load >= 0) begin
            // Work right to left so each row sees the old left neighbour.
            for (int c = N-1; c > 0; c--) begin
                for (int r = 0; r < 3; r++)
                    weights[load][r][c] = weights[load][r+1][c-1];
                weights[load][3][c] = weight_cross_i[(c-1)*8 +: 8];
            end
            for (int r = 0; r < 4; r++)
                weights[load][r][0] = weight_left_i[r*8 +: 8];
        end
        #1;
        if (psum_valid_o !== n_mask || weight_bank_sel_o !== sel)
            $fatal(1, "Control mismatch cycle=%0d", cycles);
        for (int c = 0; c < N; c++) begin
            idx = (c+4) % N;
            if (|k_mask) expected_act[c*8 +: 8] = act_i[idx*8 +: 8];
            if (act_valid_o[c] !== k_mask[idx] || act_o[c*8 +: 8] !== expected_act[c*8 +: 8])
                $fatal(1, "Activation mismatch cycle=%0d col=%0d", cycles, c);
            if (psum_o[c*W +: W] !== expected[c] || (n_mask[c] && $isunknown(expected[c])))
                $fatal(1, "PSUM mismatch cycle=%0d col=%0d got=%h expected=%h",
                       cycles, c, psum_o[c*W +: W], expected[c]);
        end
        cycles++;
        @(negedge clk);
    endtask

    logic [N-1:0] k_bits, n_bits;
    initial begin
        check_reset();
        repeat (N) step(0, 1, '0, '0);
        // Compute on ping while filling pong, then switch back and forth.
        repeat (N) step(1, 0, '1, '1);
        step(-1, 1, '0, '1); // Hold known activation data while clearing valid.
        for (int k = 0; k <= N; k++) begin
            for (int c = 0; c < N; c++) k_bits[c] = (c < k);
            step(-1, 0, k_bits, '1);
            step(-1, 1, k_bits, '1);
        end
        check_reset();
        repeat (N) step(0, 1, '1, '1);
        repeat (200) begin
            for (int c = 0; c < N; c++) begin
                k_bits[c] = $urandom;
                n_bits[c] = $urandom;
            end
            step(-1, $urandom, k_bits, n_bits);
        end
        $display("PASS pe_group: cols=%0d acc=%0d cycles=%0d", N, W, cycles);
        $finish;
    end
endmodule

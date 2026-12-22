// 方形 FIR-WS 阵列独立测试，在仓库根目录执行
// iverilog -g2012 -s pe_array_tb -o /tmp/pe_array_tb \
//   coralnpu/hdl/verilog/matrix/{booth_encoder,booth_ppg,csa_tree,pe_dot,pe_group,pe_array}.sv coralnpu/tests/cocotb/pe_array_tb.sv
// vvp /tmp/pe_array_tb
module pe_array_tb #(parameter int N = 32, DP_SIZE = 4);
    localparam int W = 16 + $clog2(N);
    localparam int STAGES = N / DP_SIZE;
    localparam int PRE2 = (STAGES >= 2) ? STAGES-2 : 0;
    logic clk = 0, rst_n = 0;
    logic load_weight_ping_i, load_weight_pong_i, weight_bank_sel_i;
    logic [N*8-1:0] weight_tile_i, act_top_i;
    logic [N-1:0] psum_top_valid_i, act_top_valid_i;
    logic psum_valid_o, psum_pre_valid_o, psum_pre2_valid_o;
    logic [N*W-1:0] psum_bottom_o;

    pe_array #(.TILE_ROWS(N), .TILE_COLS(N), .PE_ACC_WIDTH(W), .DP_SIZE(DP_SIZE)) dut (.*);
    always #5 clk = ~clk;

    // Reference model uses logical B[k][n], independent of physical placement.
    logic signed [7:0] b [0:1][0:N-1][0:N-1];
    logic [N-1:0] valid [0:STAGES];
    logic signed [W-1:0] result [0:STAGES][0:N-1];
    integer cycles = 0, checked = 0;

    // Column -1 disables loading. A zero output count inserts a bubble.
    task automatic step(input integer col, input logic load_bank, sel,
                        input integer k_len, n_len, input logic extreme);
        integer x, y, sum;
        load_weight_ping_i = (col >= 0) && !load_bank;
        load_weight_pong_i = (col >= 0) && load_bank;
        weight_bank_sel_i = sel;
        for (int k = 0; k < N; k++) begin
            if (col >= 0) begin
                b[load_bank][k][col] = extreme ? 8'h80 : $urandom;
                weight_tile_i[k*8 +: 8] = b[load_bank][k][col];
            end
            act_top_valid_i[k] = (k < k_len);
            act_top_i[k*8 +: 8] = (k < k_len) ? (extreme ? 8'h80 : $urandom) : 8'hxx;
            psum_top_valid_i[k] = (k < n_len);
        end
        valid[0] = psum_top_valid_i;
        for (int c = 0; c < n_len; c++) begin
            sum = 0;
            for (int k = 0; k < k_len; k++) begin
                x = $signed(act_top_i[k*8 +: 8]);
                y = b[sel][k][c];
                sum = sum + x*y;
            end
            result[0][c] = sum[W-1:0];
        end

        // Sample just before the edge, including any combinational early tap.
        #2;
        if (psum_valid_o !== valid[STAGES][0] || psum_pre_valid_o !== valid[STAGES-1][0])
            $fatal(1, "Valid/pre mismatch at cycle %0d", cycles);
        if (psum_pre2_valid_o !== ((STAGES >= 2) ? valid[PRE2][0] : 1'b0))
            $fatal(1, "Pre2 mismatch at cycle %0d", cycles);
        for (int c = 0; c < N; c++) begin
            if (valid[STAGES][c]) begin
                if (psum_bottom_o[c*W +: W] !== result[STAGES][c] || (^result[STAGES][c] === 1'bx))
                    $fatal(1, "cycle=%0d col=%0d got=%d expected=%d", cycles, c,
                           $signed(psum_bottom_o[c*W +: W]), result[STAGES][c]);
                checked++;
            end
        end
        @(posedge clk);
        for (int s = STAGES; s > 0; s--) begin
            valid[s] = valid[s-1];
            for (int c = 0; c < N; c++) result[s][c] = result[s-1][c];
        end
        cycles++;
        @(negedge clk);
    endtask

    initial begin
        for (int s = 0; s <= STAGES; s++) valid[s] = '0;
        @(negedge clk);
        rst_n = 1;
        // Reverse column load, then overlap ping computation with pong loading.
        for (int c = N-1; c >= 0; c--) step(c, 0, 0, 0, 0, 0);
        for (int c = N-1; c >= 0; c--) step(c, 1, 0, c+1, N, 0);
        for (int k = 0; k <= N; k++) begin
            step(-1, 0, 1, k, N, 0);
            step(-1, 0, 0, k, N-k, 0);
        end
        repeat (40) step(-1, 0, $urandom, $urandom_range(N), $urandom_range(N), 0);
        repeat (STAGES) step(-1, 0, 0, 0, 0, 0);
        // Reload only the active columns of a short N tile.
        for (int c = N/2; c >= 0; c--) step(c, 0, 1, N, N, 0);
        step(-1, 0, 0, N-1, N/2+1, 0);
        repeat (STAGES) step(-1, 0, 0, 0, 0, 0);
        for (int c = N-1; c >= 0; c--) step(c, 1, 0, 0, 0, 1);
        step(-1, 0, 1, N, N, 1);
        repeat (STAGES) step(-1, 0, 0, 0, 0, 0);
        $display("PASS pe_array N=%0d stages=%0d checked=%0d", N, STAGES, checked);
        $finish;
    end
endmodule

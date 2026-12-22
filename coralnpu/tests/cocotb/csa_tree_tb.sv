// 在仓库根目录执行以下命令
// iverilog -g2012 -s csa_tree_tb -o /tmp/csa_tree_tb \
//   coralnpu/hdl/verilog/matrix/csa_tree.sv coralnpu/tests/cocotb/csa_tree_tb.sv
// vvp /tmp/csa_tree_tb
module csa_tree_tb #(
    parameter int WIDTH = 21,
    parameter int NUM_INPUTS = 19
);
    logic [WIDTH-1:0] operands [0:NUM_INPUTS-1];
    wire [WIDTH-1:0] sum, carry;
    integer checks = 0;

    csa_tree #(.WIDTH(WIDTH), .NUM_INPUTS(NUM_INPUTS)) dut (.*);

    task automatic check_sum;
        logic [WIDTH-1:0] expected, actual;
        #1;
        expected = '0;
        for (int i = 0; i < NUM_INPUTS; i++)
            expected = expected + operands[i];
        actual = sum + carry;
        if (actual !== expected)
            $fatal(1, "check=%0d sum=%h carry=%h expected=%h", checks, sum, carry, expected);
        if (NUM_INPUTS == 2 && (sum !== operands[0] || carry !== operands[1]))
            $fatal(1, "Two-input bypass failed");
        if (NUM_INPUTS > 2 && carry[0] !== 1'b0)
            $fatal(1, "Unaligned carry");
        checks++;
    endtask

    initial begin
        // 全零、全一溢出、符号位以及进位链边界。
        for (int i = 0; i < NUM_INPUTS; i++) operands[i] = '0;
        check_sum();
        for (int i = 0; i < NUM_INPUTS; i++) operands[i] = '1;
        check_sum();
        for (int i = 0; i < NUM_INPUTS; i++) operands[i] = 1'b1 << (WIDTH-1);
        check_sum();

        // 逐行激励，覆盖每一级旁路。
        for (int i = 0; i < NUM_INPUTS; i++) operands[i] = '0;
        for (int i = 0; i < NUM_INPUTS; i++) begin
            operands[i] = '1;
            check_sum();
            operands[i] = '0;
        end
        repeat (1000) begin
            for (int i = 0; i < NUM_INPUTS; i++)
                operands[i] = {$urandom, $urandom};
            check_sum();
        end
        $display("PASS WIDTH=%0d NUM_INPUTS=%0d LEVELS=%0d checks=%0d",
                 WIDTH, NUM_INPUTS, dut.LEVELS, checks);
        $finish;
    end
endmodule

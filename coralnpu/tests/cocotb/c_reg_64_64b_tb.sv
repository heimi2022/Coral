`timescale 1ns/1ps

module c_reg_64_64b_tb;
`ifdef POWER_PINS
    reg vddce = 1'b0;
    reg vddpe = 1'b0;
    supply0 vss;
    wire vddce_net = vddce;
    wire vddpe_net = vddpe;
    initial begin
        #1 vddce = 1'b1;
        #1 vddpe = 1'b1;
    end
`endif
    reg clk = 1'b0;
    reg cen = 1'b1;
    reg wen = 1'b1;
    reg [5:0] addr = '0;
    reg [511:0] data = '0;
    wire [511:0] q;
    reg [511:0] expected [0:63];
    reg [511:0] held_q;

    always #5 clk = ~clk;

    C_Reg_64_64B dut (
`ifdef POWER_PINS
        .VDDCE (vddce_net), .VDDPE (vddpe_net), .VSSE (vss),
`endif
        .Q (q), .CLK (clk), .CEN (cen), .WEN (wen), .A (addr), .D (data)
    );

    initial begin
        // 地址和字节 lane 均参与数据生成，检查四颗宏的拼接顺序和地址别名。
        for (integer row = 0; row < 64; row++) begin
            for (integer byte_idx = 0; byte_idx < 64; byte_idx++)
                expected[row][byte_idx * 8 +: 8] = 8'(row * 37 + byte_idx * 13);
            @(negedge clk);
            cen = 1'b0;
            wen = 1'b0;
            addr = 6'(row);
            data = expected[row];
            @(posedge clk);
            #2;
        end
        for (integer row = 63; row >= 0; row--) begin
            @(negedge clk);
            wen = 1'b1;
            addr = 6'(row);
            @(posedge clk);
            #2;
            if (q !== expected[row])
                $fatal(1, "Read mismatch row=%0d got=%h expected=%h", row, q, expected[row]);
        end
        held_q = q;
        @(negedge clk);
        cen = 1'b1;
        wen = 1'b0;
        addr = 6'd31;
        data = ~expected[31];
        repeat (3) begin
            @(posedge clk);
            #2;
            if (q !== held_q)
                $fatal(1, "Disabled SRAM did not hold Q");
        end
        @(negedge clk);
        cen = 1'b0;
        wen = 1'b1;
        @(posedge clk);
        #2;
        if (q !== expected[31])
            $fatal(1, "Disabled write changed SRAM contents");
        @(negedge clk);
        wen = 1'b0;
        data = ~expected[31];
        @(posedge clk);
        #2;
        @(negedge clk);
        wen = 1'b1;
        @(posedge clk);
        #2;
        if (q !== ~expected[31])
            $fatal(1, "Overwrite/readback mismatch");
        $display("PASS C_Reg_64_64B: all 64 rows, byte lanes, disabled access and overwrite");
        $finish;
    end

    initial begin
        #10000;
        $fatal(1, "C_Reg_64_64B test timeout");
    end
endmodule

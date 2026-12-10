`timescale 1ns/1ps

module ab_reg_64_32b_tb;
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
    reg [255:0] data = '0;
    wire [255:0] q;
    reg [255:0] expected [0:63];
    reg [255:0] held_q;
    integer row;
    integer byte_idx;

    always #5 clk = ~clk;

    AB_Reg_64_32B dut (
`ifdef POWER_PINS
        .VDDCE (vddce_net),
        .VDDPE (vddpe_net),
        .VSSE  (vss),
`endif
        .Q (q), .CLK (clk), .CEN (cen), .WEN (wen), .A (addr), .D (data)
    );

    initial begin
        // 地址和字节 lane 均参与数据生成，检查地址别名及两个宏的拼接顺序。
        for (row = 0; row < 64; row = row + 1) begin
            for (byte_idx = 0; byte_idx < 32; byte_idx = byte_idx + 1)
                expected[row][byte_idx * 8 +: 8] = (row * 37 + byte_idx * 13) & 255;
            @(negedge clk);
            cen = 1'b0;
            wen = 1'b0;
            addr = row;
            data = expected[row];
            @(posedge clk);
            #2;
        end
        for (row = 63; row >= 0; row = row - 1) begin
            @(negedge clk);
            wen = 1'b1;
            addr = row;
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
        $display("PASS AB_Reg_64_32B: all 64 rows, byte lanes, disabled access and overwrite");
        $finish;
    end
endmodule

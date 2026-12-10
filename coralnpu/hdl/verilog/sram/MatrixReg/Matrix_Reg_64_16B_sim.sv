`timescale 1ns/1ps

`ifdef VERILATOR
// 仅供 Verilator 使用的功能模型；综合和其它仿真器仍使用原始 compiler 宏。
// 同步读延迟一拍，CEN/WEN 低有效；写入不更新输出，不提供写穿透。
module Matrix_Reg_64_16B_sim (
`ifdef POWER_PINS
    inout wire VDDCE,
    inout wire VDDPE,
    inout wire VSSE,
`endif
    output logic [127:0] Q,
    input wire CLK,
    input wire CEN,
    input wire WEN,
    input wire [5:0] A,
    input wire [127:0] D,
    input wire [2:0] EMA,
    input wire [1:0] EMAW,
    input wire RET1N
);
    logic [127:0] memory [0:63];

    always_ff @(posedge CLK) begin
        if (RET1N && !CEN) begin
            if (!WEN)
                memory[A] <= D;
            else
                Q <= memory[A];
        end
    end
endmodule
`endif

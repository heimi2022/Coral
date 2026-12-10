`timescale 1ns/1ps

// 四颗 64 x 16B 单端口宏按位宽并联，组成 64 x 64B（4 KiB）SRAM。
// CEN/WEN 低有效；整行读写，不增加流水级，也不提供写穿透。
module C_Reg_64_64B #(
    parameter logic [2:0] EMA_VALUE  = 3'b011,
    parameter logic [1:0] EMAW_VALUE = 2'b01
) (
`ifdef POWER_PINS
    inout wire         VDDCE,
    inout wire         VDDPE,
    inout wire         VSSE,
`endif
    output wire [511:0] Q,
    input  wire         CLK,
    input  wire         CEN,
    input  wire         WEN,
    input  wire [5:0]   A,
    input  wire [511:0] D
);
    generate
        for (genvar macro_idx = 0; macro_idx < 4; macro_idx++) begin : gen_macro
            // 宏 0~3 依次保存低到高的四段 16B；四者始终同址访问。
`ifdef VERILATOR
            Matrix_Reg_64_16B_sim u_sram (
`else
            Matrix_Reg_64_16B u_sram (
`endif
`ifdef POWER_PINS
                .VDDCE (VDDCE),
                .VDDPE (VDDPE),
                .VSSE  (VSSE),
`endif
                .Q     (Q[macro_idx * 128 +: 128]),
                .CLK   (CLK),
                .CEN   (CEN),
                .WEN   (WEN),
                .A     (A),
                .D     (D[macro_idx * 128 +: 128]),
                .EMA   (EMA_VALUE),
                .EMAW  (EMAW_VALUE),
                .RET1N (1'b1)
            );
        end
    endgenerate
endmodule

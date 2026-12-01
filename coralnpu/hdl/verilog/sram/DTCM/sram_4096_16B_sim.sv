`timescale 1ns/1ps

`ifdef VERILATOR
// Two-state functional model for Verilator; synthesis uses the compiler macro.
module sram_4096_16B_sim (
`ifdef POWER_PINS
    inout wire VDDCE,
    inout wire VDDPE,
    inout wire VSSE,
`endif
    output logic [127:0] Q,
    input wire CLK,
    input wire CEN,
    input wire [127:0] WEN,
    input wire [11:0] A,
    input wire [127:0] D,
    input wire [2:0] EMA,
    input wire [1:0] EMAW,
    input wire EMAS,
    input wire GWEN,
    input wire RET1N
);
    logic [127:0] memory [0:4095];

    // Active-low enables and bit masks. Writes preserve the last read output.
    always_ff @(posedge CLK) begin
        if (RET1N && !CEN) begin
            if (!GWEN)
                memory[A] <= (memory[A] & WEN) | (D & ~WEN);
            else
                Q <= memory[A];
        end
    end
endmodule
`endif

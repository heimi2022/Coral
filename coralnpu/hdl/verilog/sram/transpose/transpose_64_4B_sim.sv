`timescale 1ns/1ps

`ifdef VERILATOR
// Functional model for Verilator. Synthesis uses the compiler macro.
module transpose_64_4B_sim (
`ifdef POWER_PINS
    inout wire VDDCE,
    inout wire VDDPE,
    inout wire VSSE,
`endif
    output logic [31:0] Q,
    input wire CLK,
    input wire CEN,
    input wire WEN,
    input wire [5:0] A,
    input wire [31:0] D,
    input wire [2:0] EMA,
    input wire [1:0] EMAW,
    input wire RET1N
);
    logic [31:0] memory [0:63];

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

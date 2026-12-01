`timescale 1ns/1ps

// 256 KiB single-port SRAM: 4096 rows x 64 bytes.
// Four 4096 x 16-byte compiler macros share a row address.
module DTCM_4096_64B #(
    parameter logic [2:0] EMA_VALUE  = 3'b011,
    parameter logic [1:0] EMAW_VALUE = 2'b01,
    parameter logic       EMAS_VALUE = 1'b0
) (
`ifdef POWER_PINS
    inout wire          VDDCE,
    inout wire          VDDPE,
    inout wire          VSSE,
`endif
    input  wire         clock,
    input  wire         write,
    input  wire [3:0]   bank_enable,
    input  wire [11:0]  addr,
    input  wire [511:0] wdata,
    input  wire [63:0]  wmask,
    output wire [511:0] rdata
);
    wire [511:0] bit_wen_n;

    generate
        for (genvar byte_idx = 0; byte_idx < 64; byte_idx++) begin : gen_byte_mask
            assign bit_wen_n[byte_idx * 8 +: 8] = {8{~wmask[byte_idx]}};
        end
        for (genvar bank_idx = 0; bank_idx < 4; bank_idx++) begin : gen_bank
`ifdef VERILATOR
            sram_4096_16B_sim u_sram (
`else
            sram_4096_16B u_sram (
`endif
`ifdef POWER_PINS
                .VDDCE(VDDCE), .VDDPE(VDDPE), .VSSE(VSSE),
`endif
                .Q(rdata[bank_idx * 128 +: 128]),
                .CLK(clock), .CEN(~bank_enable[bank_idx]),
                .WEN(bit_wen_n[bank_idx * 128 +: 128]),
                .A(addr), .D(wdata[bank_idx * 128 +: 128]),
                .EMA(EMA_VALUE), .EMAW(EMAW_VALUE), .EMAS(EMAS_VALUE),
                .GWEN(~write), .RET1N(1'b1)
            );
        end
    endgenerate
endmodule

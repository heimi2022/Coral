`timescale 1ns/1ps

// One 4 KiB transpose buffer group: 16 single-port banks of 64 x 32 bits.
module transpose_64_64B #(
    parameter logic [2:0] EMA_VALUE  = 3'b011,
    parameter logic [1:0] EMAW_VALUE = 2'b01
) (
`ifdef POWER_PINS
    inout wire         VDDCE,
    inout wire         VDDPE,
    inout wire         VSSE,
`endif
    input  wire         clock,
    input  wire         enable,
    input  wire         write,
    input  wire [95:0]  bank_addr,
    input  wire [511:0] wdata,
    output wire [511:0] rdata
);
    generate
        for (genvar bank_idx = 0; bank_idx < 16; bank_idx++) begin : gen_bank
            // Separate addresses allow a column gather across different source rows.
`ifdef VERILATOR
            transpose_64_4B_sim u_sram (
`else
            transpose_64_4B u_sram (
`endif
`ifdef POWER_PINS
                .VDDCE(VDDCE), 
                .VDDPE(VDDPE), 
                .VSSE(VSSE),
`endif
                .Q      (rdata[bank_idx * 32 +: 32]),
                .CLK    (clock), 
                .CEN    (~enable), 
                .WEN    (~write),
                .A      (bank_addr[bank_idx * 6 +: 6]),
                .D      (wdata[bank_idx * 32 +: 32]),
                .EMA    (EMA_VALUE), 
                .EMAW   (EMAW_VALUE), 
                .RET1N  (1'b1)
            );
        end
    endgenerate
endmodule

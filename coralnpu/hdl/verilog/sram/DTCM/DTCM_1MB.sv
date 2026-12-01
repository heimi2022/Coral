`timescale 1ns/1ps

// Matrix region: 1 MiB (four 256 KiB units) plus a scalar-only 64 KiB unit.
// Port 0 addresses are 64B row indices: 0..16383 matrix, 16384..17407 scalar.
module DTCM_1MB #(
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
    input  wire         reset,
    input  wire [3:0]   bank_enable0,
    input  wire         write0,
    input  wire [14:0]  addr0,
    input  wire [511:0] wdata0,
    input  wire [63:0]  wmask0,
    output wire         ready0,
    output logic        rvalid0,
    output wire [511:0] rdata0,
    input  wire         valid1,
    input  wire [13:0]  addr1,
    output wire         ready1,
    output logic        rvalid1,
    output wire [511:0] rdata1,
    input  wire         valid2,
    input  wire [13:0]  addr2,
    input  wire [511:0] wdata2,
    input  wire [63:0]  wmask2,
    output wire         ready2
);
    // Only rows 16384..17407 are implemented for the scalar unit.
    wire scalar_request = (|bank_enable0) &&
                          (addr0[14:10] == 5'b10000);
    wire matrix0_request = (|bank_enable0) && !addr0[14];
    wire [1:0] unit0 = addr0[13:12];
    wire [1:0] unit1 = addr1[13:12];
    wire [1:0] unit2 = addr2[13:12];
    wire [511:0] unit_rdata [0:3];
    wire [3:0] grant0, grant1, grant2;
    logic [1:0] next_port;
    logic [1:0] read_unit0_q, read_unit1_q;
    logic read_scalar_q;
    wire [511:0] scalar_rdata;

    generate
        for (genvar unit_idx = 0; unit_idx < 4; unit_idx++) begin : gen_matrix_unit
            localparam logic [1:0] UNIT_INDEX = unit_idx;
            wire req0 = matrix0_request && (unit0 == UNIT_INDEX);
            wire req1 = valid1 && (unit1 == UNIT_INDEX);
            wire req2 = valid2 && (unit2 == UNIT_INDEX);
            wire [2:0] requests = {req2, req1, req0};
            logic [2:0] grants;

            always @* begin
                case (next_port)
                    2'd0: grants = requests[0] ? 3'b001 :
                        requests[1] ? 3'b010 : requests[2] ? 3'b100 : 3'b000;
                    2'd1: grants = requests[1] ? 3'b010 :
                        requests[2] ? 3'b100 : requests[0] ? 3'b001 : 3'b000;
                    default: grants = requests[2] ? 3'b100 :
                        requests[0] ? 3'b001 : requests[1] ? 3'b010 : 3'b000;
                endcase
            end
            assign {grant2[unit_idx], grant1[unit_idx], grant0[unit_idx]} = grants;

            DTCM_4096_64B #(
                .EMA_VALUE(EMA_VALUE), .EMAW_VALUE(EMAW_VALUE), .EMAS_VALUE(EMAS_VALUE)
            ) u_matrix (
`ifdef POWER_PINS
                .VDDCE(VDDCE), .VDDPE(VDDPE), .VSSE(VSSE),
`endif
                .clock(clock),
                .write(grant0[unit_idx] ? write0 : grant2[unit_idx]),
                .bank_enable(({4{grant0[unit_idx]}} & bank_enable0) |
                             {4{grant1[unit_idx] || grant2[unit_idx]}}),
                .addr(grant0[unit_idx] ? addr0[11:0] :
                      grant1[unit_idx] ? addr1[11:0] : addr2[11:0]),
                .wdata(grant0[unit_idx] ? wdata0 : wdata2),
                .wmask(grant0[unit_idx] ? wmask0 : wmask2),
                .rdata(unit_rdata[unit_idx])
            );
        end
    endgenerate

    DTCM_1024_64B #(
        .EMA_VALUE(EMA_VALUE), .EMAW_VALUE(EMAW_VALUE), .EMAS_VALUE(EMAS_VALUE)
    ) scalar_dtcm (
`ifdef POWER_PINS
        .VDDCE(VDDCE), .VDDPE(VDDPE), .VSSE(VSSE),
`endif
        .clock(clock), .bank_enable(bank_enable0 & {4{scalar_request}}),
        .write(write0), .addr(addr0[9:0]), .wdata(wdata0), .wmask(wmask0),
        .rdata(scalar_rdata)
    );

    assign ready0 = scalar_request || (|grant0);
    assign ready1 = |grant1;
    assign ready2 = |grant2;
    assign rdata0 = read_scalar_q ? scalar_rdata : unit_rdata[read_unit0_q];
    assign rdata1 = unit_rdata[read_unit1_q];

    always @(posedge clock) begin
        if (reset) begin
            next_port <= 2'd0;
            rvalid0 <= 1'b0;
            rvalid1 <= 1'b0;
            read_scalar_q <= 1'b0;
            read_unit0_q <= 2'b00;
            read_unit1_q <= 2'b00;
        end else begin
            if (|(grant0 & {4{1'b1}})) next_port <= 2'd1;
            else if (|grant1) next_port <= 2'd2;
            else if (|grant2) next_port <= 2'd0;
            rvalid0 <= ((|grant0) && !write0) ||
                       (scalar_request && !write0);
            rvalid1 <= |grant1;
            if (ready0 && !write0) begin
                read_scalar_q <= scalar_request;
                read_unit0_q <= unit0;
            end
            if (ready1) read_unit1_q <= unit1;
        end
    end
endmodule

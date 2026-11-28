`timescale 1ns/1ps

// 256 KiB DTCM: four independently arbitrated 64 KiB single-port units.
// Hold each request stable until ready; the rising edge accepts the access.
// Read data is valid with rvalid after that edge; writes need no response.
module DTCM_256KB #(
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

    // Port 0 selects one or more 16-byte banks. Zero means no request.
    input  wire [3:0]   bank_enable0,
    input  wire         write0,
    input  wire [11:0]  addr0,
    input  wire [511:0] wdata0,
    input  wire [63:0]  wmask0,
    output wire         ready0,
    output logic        rvalid0,
    output wire [511:0] rdata0,

    // Port 1 reads all four 16-byte banks.
    input  wire         valid1,
    input  wire [11:0]  addr1,
    output wire         ready1,
    output logic        rvalid1,
    output wire [511:0] rdata1,

    // Port 2 writes all four banks, with one mask bit per byte.
    input  wire         valid2,
    input  wire [11:0]  addr2,
    input  wire [511:0] wdata2,
    input  wire [63:0]  wmask2,
    output wire         ready2
);

    wire [3:0] request0_unit;
    wire [3:0] request1_unit;
    wire [3:0] request2_unit;
    wire [3:0] grant0_unit;
    wire [3:0] grant1_unit;
    wire [3:0] grant2_unit;
    wire [3:0] contended_unit;
    wire [511:0] unit_rdata [0:3];
    // At most one unit can be contended by three single-request ports.
    // Share the starting port for cyclic priority: 0 -> 1 -> 2 -> 0.
    logic [1:0] next_port;
    logic [1:0] read_unit0_q;
    logic [1:0] read_unit1_q;

    logic [3:0] unit_bank_enable [0:3];
    logic       unit_write [0:3];
    logic [9:0] unit_addr [0:3];
    logic [511:0] unit_wdata [0:3];
    logic [63:0] unit_wmask [0:3];

    generate
        for (genvar unit_idx = 0; unit_idx < 4; unit_idx++) begin : gen_unit
            localparam logic [1:0] UNIT_INDEX = unit_idx;

            assign request0_unit[unit_idx] = (|bank_enable0) &&
                (addr0[11:10] == UNIT_INDEX);
            assign request1_unit[unit_idx] = valid1 && (addr1[11:10] == UNIT_INDEX);
            assign request2_unit[unit_idx] = valid2 && (addr2[11:10] == UNIT_INDEX);

            wire [2:0] requests = {request2_unit[unit_idx],
                request1_unit[unit_idx], request0_unit[unit_idx]};
            logic [2:0] grants;
            // Skip inactive ports in cyclic order; each unit grants at most one.
            always_comb begin
                case (next_port)
                    2'd0: grants = requests[0] ? 3'b001 :
                        requests[1] ? 3'b010 : requests[2] ? 3'b100 : 3'b000;
                    2'd1: grants = requests[1] ? 3'b010 :
                        requests[2] ? 3'b100 : requests[0] ? 3'b001 : 3'b000;
                    default: grants = requests[2] ? 3'b100 :
                        requests[0] ? 3'b001 : requests[1] ? 3'b010 : 3'b000;
                endcase
            end
            assign {grant2_unit[unit_idx], grant1_unit[unit_idx],
                grant0_unit[unit_idx]} = grants;
            assign contended_unit[unit_idx] =
                (requests[0] && requests[1]) ||
                (requests[0] && requests[2]) ||
                (requests[1] && requests[2]);

            assign unit_bank_enable[unit_idx] =
                ({4{grant0_unit[unit_idx]}} & bank_enable0) |
                {4{grant1_unit[unit_idx] || grant2_unit[unit_idx]}};
            assign unit_write[unit_idx] = grant0_unit[unit_idx] ? write0 : grant2_unit[unit_idx];
            assign unit_addr[unit_idx] = grant0_unit[unit_idx] ? addr0[9:0] :
                grant1_unit[unit_idx] ? addr1[9:0] : addr2[9:0];
            assign unit_wdata[unit_idx] = grant0_unit[unit_idx] ? wdata0 : wdata2;
            assign unit_wmask[unit_idx] = grant0_unit[unit_idx] ? wmask0 : wmask2;

            DTCM_1024_64B #(
                .EMA_VALUE  (EMA_VALUE),
                .EMAW_VALUE (EMAW_VALUE),
                .EMAS_VALUE (EMAS_VALUE)
            ) u_sram (
`ifdef POWER_PINS
                .VDDCE (VDDCE),
                .VDDPE (VDDPE),
                .VSSE  (VSSE),
`endif
                .clock       (clock),
                .write       (unit_write[unit_idx]),
                .bank_enable (unit_bank_enable[unit_idx]),
                .addr        (unit_addr[unit_idx]),
                .wdata       (unit_wdata[unit_idx]),
                .wmask       (unit_wmask[unit_idx]),
                .rdata       (unit_rdata[unit_idx])
            );
        end
    endgenerate

    always_ff @(posedge clock) begin
        if (reset) begin
            next_port <= 2'd0;
        end else if (|(grant0_unit & contended_unit)) begin
            next_port <= 2'd1;
        end else if (|(grant1_unit & contended_unit)) begin
            next_port <= 2'd2;
        end else if (|(grant2_unit & contended_unit)) begin
            next_port <= 2'd0;
        end
    end

    assign ready0 = |grant0_unit;
    assign ready1 = |grant1_unit;
    assign ready2 = |grant2_unit;

    always_ff @(posedge clock) begin
        if (reset) begin
            rvalid0 <= 1'b0;
            rvalid1 <= 1'b0;
            read_unit0_q <= 2'b00;
            read_unit1_q <= 2'b00;
        end else begin
            rvalid0 <= ready0 && !write0;
            rvalid1 <= ready1;
            if (ready0 && !write0) begin
                read_unit0_q <= addr0[11:10];
            end
            if (ready1) begin
                read_unit1_q <= addr1[11:10];
            end
        end
    end

    assign rdata0 = unit_rdata[read_unit0_q];
    assign rdata1 = unit_rdata[read_unit1_q];

endmodule

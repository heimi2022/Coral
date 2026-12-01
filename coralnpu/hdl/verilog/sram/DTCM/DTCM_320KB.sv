`timescale 1ns/1ps

// 原 256 KiB 供三个端口共享，追加的 64 KiB 仅供端口 0 访问。
// addr0 是 64B 行号：0~4095 访问共享区，4096~5119 访问新增单元。
// 保持请求直到 ready；读返回延迟一拍，写操作在握手时钟沿完成。
module DTCM_320KB #(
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
    input  wire [12:0]  addr0,
    input  wire [511:0] wdata0,
    input  wire [63:0]  wmask0,
    output wire         ready0,
    output wire         rvalid0,
    output wire [511:0] rdata0,

    // 矩阵端口保持 12 位行号，只能访问原来的 256 KiB。
    input  wire         valid1,
    input  wire [11:0]  addr1,
    output wire         ready1,
    output wire         rvalid1,
    output wire [511:0] rdata1,

    input  wire         valid2,
    input  wire [11:0]  addr2,
    input  wire [511:0] wdata2,
    input  wire [63:0]  wmask2,
    output wire         ready2
);

    wire shared_request = !addr0[12];
    // 完整译码单元 4，未实现的单元 5~7 不响应，也不会回绕覆盖共享区。
    wire scalar_request = (|bank_enable0) && (addr0[12:10] == 3'd4);
    wire shared_ready0;
    wire shared_rvalid0;
    wire [511:0] shared_rdata0;
    wire [511:0] scalar_rdata;
    logic scalar_rvalid;
    logic read_scalar_q;

    DTCM_256KB #(
        .EMA_VALUE  (EMA_VALUE),
        .EMAW_VALUE (EMAW_VALUE),
        .EMAS_VALUE (EMAS_VALUE)
    ) shared_dtcm (
`ifdef POWER_PINS
        .VDDCE (VDDCE),
        .VDDPE (VDDPE),
        .VSSE  (VSSE),
`endif
        .clock        (clock),
        .reset        (reset),
        .bank_enable0 (bank_enable0 & {4{shared_request}}),
        .write0       (write0),
        .addr0        (addr0[11:0]),
        .wdata0       (wdata0),
        .wmask0       (wmask0),
        .ready0       (shared_ready0),
        .rvalid0      (shared_rvalid0),
        .rdata0       (shared_rdata0),
        .valid1       (valid1),
        .addr1        (addr1),
        .ready1       (ready1),
        .rvalid1      (rvalid1),
        .rdata1       (rdata1),
        .valid2       (valid2),
        .addr2        (addr2),
        .wdata2       (wdata2),
        .wmask2       (wmask2),
        .ready2       (ready2)
    );

    // 独占单元无需仲裁；一次 16B 访问仍只开启 bank_enable0 指定的宏。
    DTCM_1024_64B #(
        .EMA_VALUE  (EMA_VALUE),
        .EMAW_VALUE (EMAW_VALUE),
        .EMAS_VALUE (EMAS_VALUE)
    ) scalar_dtcm (
`ifdef POWER_PINS
        .VDDCE (VDDCE),
        .VDDPE (VDDPE),
        .VSSE  (VSSE),
`endif
        .clock       (clock),
        .bank_enable (bank_enable0 & {4{scalar_request}}),
        .write       (write0),
        .addr        (addr0[9:0]),
        .wdata       (wdata0),
        .wmask       (wmask0),
        .rdata       (scalar_rdata)
    );

    assign ready0 = shared_ready0 || scalar_request;
    assign rvalid0 = shared_rvalid0 || scalar_rvalid;

    // 返回选择跟随已接受的读请求，不能由下一条请求的地址直接选择。
    always_ff @(posedge clock) begin
        if (reset) begin
            scalar_rvalid <= 1'b0;
            read_scalar_q <= 1'b0;
        end else begin
            scalar_rvalid <= scalar_request && !write0;
            if (ready0 && !write0) begin
                read_scalar_q <= scalar_request;
            end
        end
    end

    assign rdata0 = read_scalar_q ? scalar_rdata : shared_rdata0;

endmodule

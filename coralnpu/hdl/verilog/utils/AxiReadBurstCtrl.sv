/*
TMA 的对齐 AXI burst 读控制器。
当前 AXI 数据宽度为 512bit，每个块对应完整的 64B beat。
请求地址使用绝对 64B 行号，AXI 出口补回低 6bit；上层保证块数为 1..64 且不跨 4KB。
支持同一 ID 的多个 burst 在途，响应按请求顺序返回，不支持乱序或交织。
一次只执行一条命令，当前命令最后一个 burst 接收后，不再接收下一命令的请求，直到当前命令结束。
*/

`timescale 1ns/1ps

module AxiReadBurstCtrl #(
    parameter integer AXI_ID_WIDTH = 1,
    parameter integer AXI_ADDR_WIDTH = 32,
    parameter integer AXI_DATA_WIDTH = 512,
    parameter integer AXI_ARUSER_WIDTH = 1,
    parameter integer AXI_RUSER_WIDTH = 1,
    parameter integer READ_OUTSTANDING_DEPTH = 4
) (
    input  logic                          clk,
    input  logic                          rst_n,

    // 上层请求：burst_valid_i && !r_req_busy_o 时接收，并锁存地址、块数及命令尾标志。
    // 地址为绝对字节地址 >> 6；默认 32bit AXI 地址对应 26bit 行号。
    input  logic [AXI_ADDR_WIDTH-7:0]     burst_line_i,
    input  logic [6:0]                    burst_blocks_i,
    input  logic                          burst_valid_i,
    input  logic                          burst_cmd_last_i, // 当前 burst 是整条命令的最后一个。
    // 为 1 时允许新的 R 握手；数据下一拍输出，上层必须提前预留缓冲空间。
    input  logic                          r_receive_ready_i,
    output logic                          r_req_busy_o, // 不能接收新请求，不等同于仍有请求在途。
    output logic                          r_burst_busy_o, // 有待发或待返回请求，不包含返回寄存器。
    // 返回无 ready：valid 有效时上层必须接收；两个尾拍状态与返回数据对齐。
    output logic                          r_beat_valid_o,
    output logic [AXI_DATA_WIDTH-1:0]     r_beat_data_o,
    output logic                          r_cmd_last_o,
    output logic                          r_burst_done_error_o,

    // AXI 读地址通道：一次 AR 握手提交一个 burst。
    output logic [AXI_ID_WIDTH-1:0]       M_AXI_ARID,
    output logic [AXI_ADDR_WIDTH-1:0]     M_AXI_ARADDR,
    output logic [7:0]                    M_AXI_ARLEN,
    output logic [2:0]                    M_AXI_ARSIZE,
    output logic [1:0]                    M_AXI_ARBURST,
    output logic                          M_AXI_ARLOCK,
    output logic [3:0]                    M_AXI_ARCACHE,
    output logic [2:0]                    M_AXI_ARPROT,
    output logic [3:0]                    M_AXI_ARQOS,
    output logic [AXI_ARUSER_WIDTH-1:0]   M_AXI_ARUSER,
    output logic                          M_AXI_ARVALID,
    input  logic                          M_AXI_ARREADY,

    // AXI 读数据通道：依赖对端按同 ID 顺序返回，当前不校验 RID 或返回拍数。
    input  logic [AXI_ID_WIDTH-1:0]       M_AXI_RID,
    input  logic [AXI_DATA_WIDTH-1:0]     M_AXI_RDATA,
    input  logic [1:0]                    M_AXI_RRESP,
    input  logic                          M_AXI_RLAST,
    input  logic [AXI_RUSER_WIDTH-1:0]    M_AXI_RUSER,
    input  logic                          M_AXI_RVALID,
    output logic                          M_AXI_RREADY
);

    localparam integer OUTSTANDING_COUNT_W =
        (READ_OUTSTANDING_DEPTH < 2) ? 1 : $clog2(READ_OUTSTANDING_DEPTH + 1);

    // 一级 AR 请求寄存器；在途计数包含这里尚未完成 AR 握手的请求。
    logic ar_issue_valid;
    logic [AXI_ADDR_WIDTH-7:0] issue_line;
    logic [7:0] issue_arlen;
    logic req_ready, req_accept, ar_fire;
    logic outstanding_full, outstanding_empty;
    logic [OUTSTANDING_COUNT_W-1:0] outstanding_count_q;
    logic last_request_seen_q;
    logic command_last_fire;
    logic r_fire, r_last_fire;
    logic resp_error_seen, read_resp_error;

    // req_accept 是接收上层请求，ar_fire 是外部 AXI 接收请求，两者不是同一次握手。
    // 请求寄存器为空或旧请求本拍发出，并且仍有在途名额时，才允许接收新请求。
    assign ar_fire = M_AXI_ARVALID && M_AXI_ARREADY;
    assign req_ready = (!ar_issue_valid || ar_fire) && !outstanding_full;
    assign req_accept = burst_valid_i && req_ready;
    assign r_req_busy_o = !req_ready;

    // AR 背压期间保持请求；旧请求握手当拍可接收下一请求。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            ar_issue_valid <= 1'b0;
        else if (req_accept)
            ar_issue_valid <= 1'b1;
        else if (ar_fire)
            ar_issue_valid <= 1'b0;
    end

    // 数据字段无需复位，ar_issue_valid 为零时无效；ARLEN 按“拍数减一”编码。
    always @(posedge clk) begin
        if (req_accept) begin
            issue_line <= burst_line_i;
            issue_arlen <= {1'b0, burst_blocks_i} - 8'd1;
        end
    end

    // 所有请求使用同一 ID；每拍固定 64B，burst 内地址按 64B 递增。
    assign M_AXI_ARID = '0;
    assign M_AXI_ARSIZE = 3'd6;         // 一拍64B
    assign M_AXI_ARBURST = 2'b01;
    assign M_AXI_ARLOCK = 1'b0;
    assign M_AXI_ARCACHE = 4'b0010;
    assign M_AXI_ARPROT = '0;
    assign M_AXI_ARQOS = '0;
    assign M_AXI_ARUSER = 'd1;
    assign M_AXI_ARVALID = ar_issue_valid;
    assign M_AXI_ARADDR = {issue_line, 6'b0};
    assign M_AXI_ARLEN = issue_arlen;       // 多少拍

    // 接收请求加一，接收 burst 尾拍减一，两者同拍发生时计数保持。
    // 满时仍等待下一拍释放名额，保留原先不做同拍释放旁路的行为。
    assign outstanding_empty = outstanding_count_q == '0;
    assign outstanding_full = outstanding_count_q == OUTSTANDING_COUNT_W'(READ_OUTSTANDING_DEPTH);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            outstanding_count_q <= '0;
        else begin
            case ({req_accept, r_last_fire})
                2'b10: outstanding_count_q <= outstanding_count_q + 1'b1;
                2'b01: outstanding_count_q <= outstanding_count_q - 1'b1;
                default: ;
            endcase
        end
    end

    // 单命令按序返回：尾请求已接收且只剩一个在途 burst，其尾拍就是命令尾拍。
    // 使用更新前的计数；接收尾请求与旧 burst 返回同拍时，不会误判旧 burst 为命令尾。
    assign command_last_fire = r_last_fire && last_request_seen_q &&
                               outstanding_count_q == OUTSTANDING_COUNT_W'(1);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            last_request_seen_q <= 1'b0;
        else if (req_accept && burst_cmd_last_i)
            last_request_seen_q <= 1'b1;
        else if (command_last_fire)
            last_request_seen_q <= 1'b0;
    end

    // 上层 ready 拉低只阻止新的 R 握手，不撤回已握手、下一拍将送给上层的数据。
    assign M_AXI_RREADY = !outstanding_empty && r_receive_ready_i;
    assign r_fire = M_AXI_RVALID && M_AXI_RREADY;
    assign r_last_fire = r_fire && M_AXI_RLAST;
    assign r_burst_busy_o = ar_issue_valid || !outstanding_empty;

    // RRESP[1] 覆盖 SLVERR/DECERR，只记录实际握手的响应。
    // 错误在当前 burst 内保持，到尾拍汇总输出后清除，不负责取消后续请求。
    assign read_resp_error = r_fire && M_AXI_RRESP[1];
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            resp_error_seen <= 1'b0;
        else if (r_last_fire)
            resp_error_seen <= 1'b0;
        else if (read_resp_error)
            resp_error_seen <= 1'b1;
    end

    // 数据寄存一拍，不做字节选择或拼接；无握手时保留旧数据，由 valid 指示有效性。
    always @(posedge clk) begin
        if (r_fire)
            r_beat_data_o <= M_AXI_RDATA;
    end

    // 尾标志是事件脉冲，不是整条搬运的完成通知；DTCM 是否写完由 TMALoad 判断。
    // 错误同时考虑此前记录和当前尾拍；非阻塞赋值保证清零前的记录参与汇总。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            r_beat_valid_o <= 1'b0;
            r_cmd_last_o <= 1'b0;
            r_burst_done_error_o <= 1'b0;
        end else begin
            r_beat_valid_o <= r_fire;
            r_cmd_last_o <= command_last_fire;
            r_burst_done_error_o <= r_last_fire && (resp_error_seen || read_resp_error);
        end
    end

endmodule

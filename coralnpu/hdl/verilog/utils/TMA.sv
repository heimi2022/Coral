/*
当前实现 假设 DDR 传输过程中不会出现错误，且不支持中途取消命令。
因此没有给出错误状态输出，命令完成后直接通知 Core。

2026-12-11 wjj TMA 当前与 Core 同步，后续可以修改为异步方式
可以做一个mmio 寄存器，TMA 忙碌时写一个值，TMA空闲时写另一个值
Core 轮询这个寄存器来判断 TMA 是否空闲
*/

module TMA #(
    parameter int ROB_AGE_W = 7,
    parameter int AXI_ADDR_W = 32,
    parameter int AXI_DATA_W = 512,
    parameter int AXI_ID_W   = 1,
    parameter int READ_OUTSTANDING_DEPTH = 8,
    parameter int WRITE_OUTSTANDING_DEPTH = 4,
    parameter int CMD_QUEUE_DEPTH = 8,
    // DTCM 的绝对字节基地址，要求 64B 对齐。
    parameter logic [20:0] DTCM_BASE = 21'h10000
) (
    input  logic                     clk,
    input  logic                     rst_n,

    // 与 Core 的 TmaCommand 对应；两个行号均为绝对字节地址除以 64。
    input  logic                     tma_valid_i,
    output logic                     tma_ready_o,
    input  logic [ROB_AGE_W-1:0]     tma_rob_age_i,
    input  logic                     tma_ddr_to_dtcm_i,
    input  logic [14:0]              tma_dtcm_line_i,
    input  logic [14:0]              tma_descriptor_line_i,
    input  logic [9:0]               tma_stride_lines_i,
    input  logic [9:0]               tma_rows_i,
    input  logic [7:0]               tma_row_blocks_i,

    // DTCM 读写共用口；valid && ready 时接收，写入固定覆盖完整 64B。
    // 背压时请求字段必须保持。
    output logic                     dtcm_valid_o,
    input  logic                     dtcm_ready_i,
    output logic                     dtcm_write_o,
    // DTCM 内部的 64B 行号，已经减去 DTCM_BASE 对应的行号。
    output logic [14:0]              dtcm_addr_o,
    output logic [511:0]             dtcm_wdata_o,
    // 接收读请求后的下一拍返回；返回不支持反压，发请求前必须预留空间。
    input  logic                     dtcm_rvalid_i,
    input  logic [511:0]             dtcm_rdata_i,

    output logic                     busy_o,
    output logic                     done_valid_o,
    input  logic                     done_ready_i,
    output logic [ROB_AGE_W-1:0]     done_rob_age_o,

    // DDR AXI master read address channel。
    output logic                     m_axi_arvalid_o,
    input  logic                     m_axi_arready_i,
    output logic [AXI_ID_W-1:0]      m_axi_arid_o,
    output logic [AXI_ADDR_W-1:0]    m_axi_araddr_o,
    output logic [7:0]               m_axi_arlen_o,
    output logic [2:0]               m_axi_arsize_o,
    output logic [1:0]               m_axi_arburst_o,

    // DDR AXI master read data channel。
    input  logic                     m_axi_rvalid_i,
    output logic                     m_axi_rready_o,
    input  logic [AXI_ID_W-1:0]      m_axi_rid_i,
    input  logic [AXI_DATA_W-1:0]    m_axi_rdata_i,
    input  logic [1:0]               m_axi_rresp_i,
    input  logic                     m_axi_rlast_i,

    // DDR AXI master write channels.
    output logic                     m_axi_awvalid_o,
    input  logic                     m_axi_awready_i,
    output logic [AXI_ID_W-1:0]      m_axi_awid_o,
    output logic [AXI_ADDR_W-1:0]    m_axi_awaddr_o,
    output logic [7:0]               m_axi_awlen_o,
    output logic [2:0]               m_axi_awsize_o,
    output logic [1:0]               m_axi_awburst_o,
    output logic                     m_axi_wvalid_o,
    input  logic                     m_axi_wready_i,
    output logic [AXI_DATA_W-1:0]    m_axi_wdata_o,
    output logic [AXI_DATA_W/8-1:0]  m_axi_wstrb_o,
    output logic                     m_axi_wlast_o,
    input  logic                     m_axi_bvalid_i,
    output logic                     m_axi_bready_o,
    input  logic [AXI_ID_W-1:0]      m_axi_bid_i,
    input  logic [1:0]               m_axi_bresp_i
);

    localparam int CMD_DATA_W = ROB_AGE_W + 59;
    localparam logic [14:0] DTCM_BASE_LINE = DTCM_BASE[20:6];
    typedef enum logic [2:0] {
        IDLE,
        DESCRIPTOR_REQUEST,
        DESCRIPTOR_RESPONSE,
        DESCRIPTOR_READY,
        LOAD_WAIT,
        STORE_WAIT,
        COMPLETION
    } state_t;
    state_t state_q, state_next;
    logic [14:0] dtcm_absolute_line;
    logic descriptor_fire;
    logic [25:0] ddr_base_line_q, ddr_stride_lines_q;
    logic load_valid, load_ready;
    logic load_done_valid, load_done_ready;
    logic load_write_valid, load_write_ready;
    logic [14:0] load_write_addr;
    logic [511:0] load_write_data;
    logic store_valid, store_ready;
    logic store_done_valid, store_done_ready;
    logic store_read_valid, store_read_ready;
    logic [14:0] store_read_addr;
    logic store_rvalid;

    logic [CMD_DATA_W-1:0] cmd_fifo_data_in, cmd_fifo_data_out;
    logic cmd_fifo_full, cmd_fifo_empty;
    logic cmd_push, cmd_start;
    logic command_active_q;
    logic [ROB_AGE_W-1:0] cmd_rob_age;
    logic cmd_ddr_to_dtcm;
    logic [14:0] cmd_dtcm_line;
    logic [14:0] cmd_descriptor_line;
    logic [9:0] cmd_stride_lines, cmd_rows;
    logic [7:0] cmd_row_blocks;

    // 当前命令独立于 FIFO 队头保存；后续描述符读取和搬运均使用这一份上下文。
    logic [ROB_AGE_W-1:0] rob_age_q;
    logic ddr_to_dtcm_q;
    // 绝对字节地址低 6 位恒为零，只保存行号；恢复地址时拼接 6'b0。
    logic [14:0] dtcm_line_q;
    logic [14:0] descriptor_line_q;
    logic [9:0] stride_lines_q, rows_q;
    logic [7:0] row_blocks_q;

    assign tma_ready_o = !cmd_fifo_full;
    assign cmd_push = tma_valid_i && tma_ready_o;
    assign cmd_fifo_data_in = {tma_rob_age_i, tma_ddr_to_dtcm_i, tma_dtcm_line_i,
        tma_descriptor_line_i, tma_stride_lines_i, tma_rows_i, tma_row_blocks_i};

    fifo #(
        .DATA_WIDTH (CMD_DATA_W),
        .DEPTH      (CMD_QUEUE_DEPTH)
    ) u_cmd_fifo (
        .clk        (clk),
        .rst_n      (rst_n),
        .wr_en_i    (cmd_push),
        .wr_data_i  (cmd_fifo_data_in),
        .full_o     (cmd_fifo_full),
        .rd_en_i    (cmd_start),
        .rd_data_o  (cmd_fifo_data_out),
        .empty_o    (cmd_fifo_empty)
    );

    assign {cmd_rob_age, cmd_ddr_to_dtcm, cmd_dtcm_line, cmd_descriptor_line,
            cmd_stride_lines, cmd_rows, cmd_row_blocks} = cmd_fifo_data_out;
    assign command_active_q = state_q != IDLE;
    assign cmd_start = !command_active_q && !cmd_fifo_empty;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rob_age_q           <= '0;
            ddr_to_dtcm_q       <= 1'b0;
            dtcm_line_q         <= '0;
            descriptor_line_q   <= '0;
            stride_lines_q      <= '0;
            rows_q              <= '0;
            row_blocks_q        <= '0;
        end else if (cmd_start) begin
            rob_age_q           <= cmd_rob_age;
            ddr_to_dtcm_q       <= cmd_ddr_to_dtcm;
            dtcm_line_q         <= cmd_dtcm_line;
            descriptor_line_q   <= cmd_descriptor_line;
            stride_lines_q      <= cmd_stride_lines;
            rows_q              <= cmd_rows;
            row_blocks_q        <= cmd_row_blocks;
        end
    end

    // 请求握手后撤销 valid，避免仲裁释放后重复读取同一描述符。
    // 完成通知握手前始终保留当前命令，不能提前启动下一条命令。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            state_q <= IDLE;
        else
            state_q <= state_next;
    end

    assign descriptor_fire = state_q == DESCRIPTOR_REQUEST && dtcm_ready_i;
    always @* begin
        state_next = state_q;
        case (state_q)
            IDLE: if (cmd_start) state_next = DESCRIPTOR_REQUEST;
            DESCRIPTOR_REQUEST: if (descriptor_fire) state_next = DESCRIPTOR_RESPONSE;
            DESCRIPTOR_RESPONSE: if (dtcm_rvalid_i) state_next = DESCRIPTOR_READY;
            DESCRIPTOR_READY: begin
                if (load_valid && load_ready) state_next = LOAD_WAIT;
                else if (store_valid && store_ready) state_next = STORE_WAIT;
            end
            LOAD_WAIT: if (load_done_valid) state_next = COMPLETION;
            STORE_WAIT: if (store_done_valid) state_next = COMPLETION;
            COMPLETION: if (done_valid_o && done_ready_i) state_next = IDLE;
            default: state_next = IDLE;
        endcase
    end

    // 描述符低 8B 保存 DDR 起始行号和行跨度，各占一字的低 26bit，单位为 64B。
    // 只接受已握手请求的返回；空闲、请求背压和 READY 期间的输入不会覆盖上下文。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ddr_base_line_q <= '0;
            ddr_stride_lines_q <= '0;
        end else if (state_q == DESCRIPTOR_RESPONSE && dtcm_rvalid_i) begin
            ddr_base_line_q <= dtcm_rdata_i[25:0];
            ddr_stride_lines_q <= dtcm_rdata_i[57:32];
        end
    end

    // 描述符读取、Load 写入和 Store 读取分阶段独占 DTCM 端口，无需额外仲裁。
    // 基地址转换集中在接口出口，CoreAxi 可直接连接 DTCM 的本地行号端口。
    assign dtcm_absolute_line = state_q == LOAD_WAIT ? load_write_addr :
                                state_q == STORE_WAIT ? store_read_addr : descriptor_line_q;
    assign dtcm_addr_o = dtcm_absolute_line - DTCM_BASE_LINE;
    assign dtcm_valid_o = state_q == DESCRIPTOR_REQUEST ||
                          (state_q == LOAD_WAIT && load_write_valid) ||
                          (state_q == STORE_WAIT && store_read_valid);
    assign dtcm_write_o = state_q == LOAD_WAIT;
    assign dtcm_wdata_o = state_q == LOAD_WAIT ? load_write_data : '0;
    assign load_write_ready = state_q == LOAD_WAIT && dtcm_ready_i;
    assign store_read_ready = state_q == STORE_WAIT && dtcm_ready_i;
    // 描述符返回只能更新顶层上下文，不能被 Store 当成源数据压入 FIFO。
    assign store_rvalid = state_q == STORE_WAIT && dtcm_rvalid_i;

    assign load_valid = state_q == DESCRIPTOR_READY && ddr_to_dtcm_q;
    assign store_valid = state_q == DESCRIPTOR_READY && !ddr_to_dtcm_q;
    assign load_done_ready = state_q == COMPLETION && ddr_to_dtcm_q && done_ready_i;
    assign store_done_ready = state_q == COMPLETION && !ddr_to_dtcm_q && done_ready_i;

    TMALoad #(
        .AXI_ADDR (AXI_ADDR_W),
        .AXI_DATA (AXI_DATA_W),
        .AXI_ID   (AXI_ID_W),
        .READ_OUTSTANDING_DEPTH (READ_OUTSTANDING_DEPTH)
    ) u_load (
        .clk (clk),
        .rst_n (rst_n),
        .load_valid_i (load_valid),
        .load_ready_o (load_ready),
        .load_ddr_line_i (ddr_base_line_q),
        .load_ddr_stride_lines_i (ddr_stride_lines_q),
        .load_dtcm_line_i (dtcm_line_q),
        .load_dtcm_stride_lines_i (stride_lines_q),
        .load_rows_i (rows_q),
        .load_row_blocks_i (row_blocks_q),
        .done_valid_o (load_done_valid),
        .done_ready_i (load_done_ready),
        .dtcm_write_valid_o (load_write_valid),
        .dtcm_write_ready_i (load_write_ready),
        .dtcm_write_addr_o (load_write_addr),
        .dtcm_write_data_o (load_write_data),
        .m_axi_arvalid_o (m_axi_arvalid_o),
        .m_axi_arready_i (m_axi_arready_i),
        .m_axi_arid_o (m_axi_arid_o),
        .m_axi_araddr_o (m_axi_araddr_o),
        .m_axi_arlen_o (m_axi_arlen_o),
        .m_axi_arsize_o (m_axi_arsize_o),
        .m_axi_arburst_o (m_axi_arburst_o),
        .m_axi_rvalid_i (m_axi_rvalid_i),
        .m_axi_rready_o (m_axi_rready_o),
        .m_axi_rid_i (m_axi_rid_i),
        .m_axi_rdata_i (m_axi_rdata_i),
        .m_axi_rresp_i (m_axi_rresp_i),
        .m_axi_rlast_i (m_axi_rlast_i)
    );

    TMAStore #(
        .AXI_ADDR_W (AXI_ADDR_W),
        .AXI_DATA_W (AXI_DATA_W),
        .AXI_ID_W   (AXI_ID_W),
        .WRITE_OUTSTANDING_DEPTH (WRITE_OUTSTANDING_DEPTH)
    ) u_store (
        .clk (clk),
        .rst_n (rst_n),
        .store_valid_i (store_valid),
        .store_ready_o (store_ready),
        .store_ddr_line_i (ddr_base_line_q),
        .store_ddr_stride_lines_i (ddr_stride_lines_q),
        .store_dtcm_line_i (dtcm_line_q),
        .store_dtcm_stride_lines_i (stride_lines_q),
        .store_rows_i (rows_q),
        .store_row_blocks_i (row_blocks_q),
        .dtcm_read_valid_o (store_read_valid),
        .dtcm_read_ready_i (store_read_ready),
        .dtcm_read_addr_o (store_read_addr),
        .dtcm_rvalid_i (store_rvalid),
        .dtcm_rdata_i (dtcm_rdata_i),
        .done_valid_o (store_done_valid),
        .done_ready_i (store_done_ready),
        .m_axi_awvalid_o (m_axi_awvalid_o),
        .m_axi_awready_i (m_axi_awready_i),
        .m_axi_awid_o (m_axi_awid_o),
        .m_axi_awaddr_o (m_axi_awaddr_o),
        .m_axi_awlen_o (m_axi_awlen_o),
        .m_axi_awsize_o (m_axi_awsize_o),
        .m_axi_awburst_o (m_axi_awburst_o),
        .m_axi_wvalid_o (m_axi_wvalid_o),
        .m_axi_wready_i (m_axi_wready_i),
        .m_axi_wdata_o (m_axi_wdata_o),
        .m_axi_wstrb_o (m_axi_wstrb_o),
        .m_axi_wlast_o (m_axi_wlast_o),
        .m_axi_bvalid_i (m_axi_bvalid_i),
        .m_axi_bready_o (m_axi_bready_o),
        .m_axi_bid_i (m_axi_bid_i),
        .m_axi_bresp_i (m_axi_bresp_i)
    );

    // 当前执行端保持完成状态；顶层按方向选择结果并补上 ROB 年龄。
    assign done_valid_o = state_q == COMPLETION &&
                          (ddr_to_dtcm_q ? load_done_valid : store_done_valid);
    assign done_rob_age_o = rob_age_q;
    assign busy_o = command_active_q || !cmd_fifo_empty || cmd_push;

endmodule

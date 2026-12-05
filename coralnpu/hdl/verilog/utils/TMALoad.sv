/*
DDR → DTCM Load 执行端，无命令队列，一次执行一条命令。
DDR/DTCM 的 base 均使用绝对 64B 行号，stride 均使用 64B 为单位的行跨度。
每行搬运 row_blocks 个完整 64B 块，两侧 base/stride 均要求 64B 对齐。
请求侧按 64B 块计数，每行按 4KB 边界拆分；暂不合并相邻逻辑行。
AXI 返回按完整 64B 块进入两项 FIFO，不再进行字节移位或跨拍拼接。
*/

module TMALoad #(
    parameter int AXI_ADDR = 32,
    parameter int AXI_DATA = 512,
    parameter int AXI_ID   = 1,
    parameter int READ_OUTSTANDING_DEPTH = 4
) (
    input  logic                     clk,
    input  logic                     rst_n,

    // 命令在 load_valid_i && load_ready_o 时锁存，参数来自顶层命令及描述符。
    input  logic                     load_valid_i,
    output logic                     load_ready_o,
    input  logic [25:0]              load_ddr_line_i,
    input  logic [25:0]              load_ddr_stride_lines_i,
    input  logic [14:0]              load_dtcm_line_i,
    input  logic [9:0]               load_dtcm_stride_lines_i,
    input  logic [9:0]               load_rows_i,
    input  logic [7:0]               load_row_blocks_i,

    // ------------------------------------------------------------------------
    // 返回给顶层的 load 子系统状态。
    // ------------------------------------------------------------------------
    output logic                     done_valid_o,
    input  logic                     done_ready_i,
    output logic                     done_fault_o,

    // ------------------------------------------------------------------------
    // 只写 DTCM，每次写完整 64B；背压时地址和数据保持。
    // 地址为绝对行号，由 TMA 顶层统一减去 DTCM_BASE 对应的行号。
    // ------------------------------------------------------------------------
    output logic                     dtcm_write_valid_o,
    input  logic                     dtcm_write_ready_i,
    output logic [14:0]              dtcm_write_addr_o,
    output logic [511:0]             dtcm_write_data_o,

    // ------------------------------------------------------------------------
    // AXI 读 master 口。
    // ------------------------------------------------------------------------
    output logic                     m_axi_arvalid_o,
    input  logic                     m_axi_arready_i,
    output logic [AXI_ID-1:0]        m_axi_arid_o,
    output logic [AXI_ADDR-1:0]      m_axi_araddr_o,
    output logic [7:0]               m_axi_arlen_o,
    output logic [2:0]               m_axi_arsize_o,
    output logic [1:0]               m_axi_arburst_o,

    input  logic                     m_axi_rvalid_i,
    output logic                     m_axi_rready_o,
    input  logic [AXI_ID-1:0]        m_axi_rid_i,
    input  logic [AXI_DATA-1:0]      m_axi_rdata_i,
    input  logic [1:0]               m_axi_rresp_i,
    input  logic                     m_axi_rlast_i
);

    logic                          cmd_start;

    logic                          issue_cmd_active;
    logic [25:0]                   issue_row_base_line_q;
    logic [25:0]                   issue_stride_lines_q;
    logic [25:0]                   issue_next_row_base_line;
    // 每行总块数在命令期间不变，由请求发射和 DTCM 写入两侧共用。
    logic [7:0]                    row_blocks_q;
    logic [7:0]                    issue_blocks_left_q;
    logic [9:0]                    issue_rows_left_q;
    logic [6:0]                    issue_page_blocks;
    logic [6:0]                    issue_burst_blocks;

    logic                          recv_cmd_active;
    logic                          recv_cmd_fault_seen;
    logic                          recv_cmd_data_done;
    logic [14:0]                   dtcm_row_base_q;
    logic [9:0]                    dtcm_stride_lines_q;
    logic [7:0]                    recv_block_q;
    logic [7:0]                    recv_block_p1;
    logic [9:0]                    recv_rows_left_q;
    logic [25:0]                   issue_line;
    logic                          issue_row_last;

    logic                          read_burst_valid;
    logic                          read_burst_fire;
    logic                          issue_cmd_done;
    logic                          issue_request_last;

    logic                          read_req_busy;
    logic                          read_busy;
    logic                          read_beat_valid;
    logic                          read_cmd_last;
    logic [AXI_DATA-1:0]           read_beat_data;
    logic                          read_burst_done_error;
    logic                          read_receive_ready;

    // FIFO 计数只包含已入队的数据；下一拍的 AXI 返回还需要单独预留空间。
    logic                          write_fifo_push;
    logic                          write_fifo_empty;
    logic [1:0]                    write_fifo_count_q;
    logic [1:0]                    write_fifo_count_next;
    logic                          dtcm_write_fire;

    logic                          recv_row_done;
    logic                          recv_last_row;
    logic                          recv_cmd_error;

    logic                          recv_cmd_success_done;
    logic                          recv_cmd_fault_done;

    logic                          m_axi_arlock_unused;
    logic [3:0]                    m_axi_arcache_unused;
    logic [2:0]                    m_axi_arprot_unused;
    logic [3:0]                    m_axi_arqos_unused;
    logic [0:0]                    m_axi_aruser_unused;
    logic [0:0]                    m_axi_ruser_tied;

// =========================================================================
// 0) 命令接收路径
// =========================================================================

    // 命令统一在 TMA 顶层排队；本模块仅锁存当前执行的一条命令。
    assign load_ready_o = !( issue_cmd_active || recv_cmd_active || done_valid_o ||
        read_busy || !write_fifo_empty || read_burst_valid );
    assign cmd_start = load_valid_i && load_ready_o;

// =========================================================================
// 1) 命令发射路径
// =========================================================================

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            issue_stride_lines_q <= '0;
            row_blocks_q <= '0;
            dtcm_stride_lines_q <= '0;
        end else if (cmd_start) begin
            issue_stride_lines_q <= load_ddr_stride_lines_i;
            row_blocks_q <= load_row_blocks_i;
            dtcm_stride_lines_q <= load_dtcm_stride_lines_i;
        end
    end

    // valid 只表示当前存在待发送请求，不依赖下层 ready。
    // ready 拉低时，issue_line 和 issue_burst_blocks 保持不变。
    assign read_burst_valid = issue_cmd_active;

    // 下层真正接收一次 burst 请求后，才推进发射侧状态。
    assign read_burst_fire = read_burst_valid && !read_req_busy;

    // 指令发射结束
    assign issue_cmd_done = issue_cmd_active && read_burst_fire && issue_request_last;

    // 指令正在发射
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            issue_cmd_active <= 1'b0;
        end else begin
            if (cmd_start) begin
                issue_cmd_active <= 1'b1;
            end else if (issue_cmd_done) begin
                issue_cmd_active <= 1'b0;
            end
        end
    end
    
    // -------------------------------------------------------------------------
    // 生成 DDR 侧下一个 burst 的起始行号
    // -------------------------------------------------------------------------

    // 一页包含 64 个 64B 块，7 位计数用于表示完整的 64 块。
    // 软件保证 base/stride 为 64B 对齐，rows/row_blocks 均非零。
    assign issue_page_blocks = 7'd64 - {1'b0, issue_line[5:0]};
    assign issue_burst_blocks = issue_blocks_left_q < {1'b0, issue_page_blocks} ?
                                issue_blocks_left_q[6:0] : issue_page_blocks;

    assign issue_row_last = issue_blocks_left_q == {1'b0, issue_burst_blocks};
    assign issue_request_last = issue_row_last && issue_rows_left_q == 10'd1;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            issue_rows_left_q <= '0;
            issue_blocks_left_q <= '0;
        end else if (cmd_start) begin
            issue_rows_left_q <= load_rows_i;
            issue_blocks_left_q <= load_row_blocks_i;
        end else if (read_burst_fire) begin
            if (issue_row_last) begin
                issue_rows_left_q <= issue_rows_left_q - 1'b1;
                issue_blocks_left_q <= row_blocks_q;
            end else begin
                issue_blocks_left_q <= issue_blocks_left_q - {1'b0, issue_burst_blocks};
            end
        end
    end

    // 25 位加法器，其实可以不用1周期做完，因为burst发出到 数据返回  之间有足够的时间。
    assign issue_next_row_base_line = issue_row_base_line_q + issue_stride_lines_q;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            issue_line <= '0;
            issue_row_base_line_q <= '0;
        end else if (cmd_start) begin
            issue_line <= load_ddr_line_i;
            issue_row_base_line_q <= load_ddr_line_i;
        end else if (read_burst_fire) begin
            if (issue_row_last) begin
                issue_line <= issue_next_row_base_line;
                issue_row_base_line_q <= issue_next_row_base_line;
            end else begin
                issue_line <= issue_line + issue_burst_blocks;
            end
        end
    end

    // -------------------------------------------------------------------------
    // AXI burst 读控制子模块
    // -------------------------------------------------------------------------
    
    // 本拍入队/写出后的占用量，决定能否接收下一拍送达 FIFO 的 AXI beat。
    // 错误后只排空 AXI 响应，不再入队，因此不受 FIFO 空间限制。
    assign read_receive_ready = !read_cmd_last && !recv_cmd_data_done &&
        (recv_cmd_error || write_fifo_count_next < 2'd2);
    assign m_axi_ruser_tied = '0;

    AxiReadBurstCtrl #(
        .AXI_ID_WIDTH         ( AXI_ID                 ),
        .AXI_ADDR_WIDTH       ( AXI_ADDR               ),
        .AXI_DATA_WIDTH       ( AXI_DATA               ),
        .AXI_ARUSER_WIDTH     ( 1                      ),
        .AXI_RUSER_WIDTH      ( 1                      ),
        .READ_OUTSTANDING_DEPTH ( READ_OUTSTANDING_DEPTH  )
    ) u_axi_read_burst_ctrl (
        .clk                 ( clk                    ),
        .rst_n               ( rst_n                  ),
        .burst_line_i        ( issue_line             ),
        .burst_blocks_i      ( issue_burst_blocks     ),
        .burst_valid_i       ( read_burst_valid       ),
        .burst_cmd_last_i    ( issue_request_last     ),
        .r_receive_ready_i   ( read_receive_ready     ),
        .r_req_busy_o        ( read_req_busy          ),
        .r_burst_busy_o      ( read_busy              ),
        .r_beat_valid_o      ( read_beat_valid        ),
        .r_cmd_last_o        ( read_cmd_last          ),
        .r_beat_data_o       ( read_beat_data         ),
        .r_burst_done_error_o( read_burst_done_error  ),
        .M_AXI_ARID          ( m_axi_arid_o           ),
        .M_AXI_ARADDR        ( m_axi_araddr_o         ),
        .M_AXI_ARLEN         ( m_axi_arlen_o          ),
        .M_AXI_ARSIZE        ( m_axi_arsize_o         ),
        .M_AXI_ARBURST       ( m_axi_arburst_o        ),
        .M_AXI_ARLOCK        ( m_axi_arlock_unused    ),
        .M_AXI_ARCACHE       ( m_axi_arcache_unused   ),
        .M_AXI_ARPROT        ( m_axi_arprot_unused    ),
        .M_AXI_ARQOS         ( m_axi_arqos_unused     ),
        .M_AXI_ARUSER        ( m_axi_aruser_unused    ),
        .M_AXI_ARVALID       ( m_axi_arvalid_o        ),
        .M_AXI_ARREADY       ( m_axi_arready_i        ),
        .M_AXI_RID           ( m_axi_rid_i            ),
        .M_AXI_RDATA         ( m_axi_rdata_i          ),
        .M_AXI_RRESP         ( m_axi_rresp_i          ),
        .M_AXI_RLAST         ( m_axi_rlast_i          ),
        .M_AXI_RUSER         ( m_axi_ruser_tied       ),
        .M_AXI_RVALID        ( m_axi_rvalid_i         ),
        .M_AXI_RREADY        ( m_axi_rready_o         )
    );

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            recv_cmd_data_done <= 1'b0;
        else if (cmd_start)
            recv_cmd_data_done <= 1'b0;
        else if (read_cmd_last)
            recv_cmd_data_done <= 1'b1;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            recv_cmd_active <= 1'b0;
        end else begin
            if (cmd_start) begin
                recv_cmd_active <= 1'b1;
            end else if (recv_cmd_success_done || recv_cmd_fault_done) begin
                recv_cmd_active <= 1'b0;
            end
        end
    end

    // =========================================================================
    // 2) receive / DTCM write 路
    // =========================================================================
    
    // AXI 整命令读过程是否出现错误。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            recv_cmd_fault_seen <= 1'b0;
        end else if (cmd_start) begin
            recv_cmd_fault_seen <= 1'b0;
        end else if (read_burst_done_error) begin
            recv_cmd_fault_seen <= 1'b1;
        end
    end

    // DTCM 地址仅在写握手后推进；行尾回到下一行起点，其余块地址加一。
    assign recv_block_p1 = recv_block_q + 1'b1;
    assign recv_row_done = dtcm_write_fire && recv_block_p1 == row_blocks_q;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            recv_block_q <= '0;
            recv_rows_left_q <= '0;
        end else if (cmd_start) begin
            recv_block_q <= '0;
            recv_rows_left_q <= load_rows_i;
        end else if (dtcm_write_fire) begin
            if (recv_row_done) begin
                recv_block_q <= '0;
                recv_rows_left_q <= recv_rows_left_q - 1'b1;
            end else begin
                recv_block_q <= recv_block_p1;
            end
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            dtcm_row_base_q <= '0;
        end else if (cmd_start) begin
            dtcm_row_base_q <= load_dtcm_line_i;
        end else if (recv_row_done) begin
            dtcm_row_base_q <= dtcm_row_base_q + dtcm_stride_lines_q;
        end
    end

    assign recv_cmd_error = recv_cmd_fault_seen || read_burst_done_error;

    assign write_fifo_push = recv_cmd_active && read_beat_valid && !recv_cmd_error;
    always @* begin
        case ({write_fifo_push, dtcm_write_fire})
            2'b10: write_fifo_count_next = write_fifo_count_q + 1'b1;
            2'b01: write_fifo_count_next = write_fifo_count_q - 1'b1;
            default: write_fifo_count_next = write_fifo_count_q;
        endcase
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            write_fifo_count_q <= '0;
        end else begin
            write_fifo_count_q <= write_fifo_count_next;
        end
    end

    fifo #(
        .DATA_WIDTH (512),
        .DEPTH      (2)
    ) pending_writes_fifo (
        .clk        (clk),
        .rst_n      (rst_n),
        .wr_en_i    (write_fifo_push),
        .wr_data_i  (read_beat_data),
        .full_o     (),
        .rd_en_i    (dtcm_write_fire),
        .rd_data_o  (dtcm_write_data_o),
        .empty_o    (write_fifo_empty)
    );

    // 错误不能撤回已经拉高 valid 的请求；先写完已入队数据，再报告失败。
    assign dtcm_write_valid_o = recv_cmd_active && !write_fifo_empty;
    assign dtcm_write_fire = dtcm_write_valid_o && dtcm_write_ready_i;
    assign dtcm_write_addr_o = dtcm_row_base_q + {7'b0, recv_block_q};

    assign recv_last_row = recv_rows_left_q == 10'd1;

    assign recv_cmd_success_done = recv_cmd_active && recv_last_row &&
                                   recv_row_done && !recv_cmd_error &&
                                   (recv_cmd_data_done || read_cmd_last);

    // 包括错误在内的全部 R 响应已排空，且没有尚未被 DTCM 接收的写请求。
    assign recv_cmd_fault_done = recv_cmd_active && recv_cmd_error &&
                                 recv_cmd_data_done && !read_beat_valid && write_fifo_empty;

    // =========================================================================
    // 4) 完成通知
    // =========================================================================
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            done_valid_o <= 1'b0;
            done_fault_o <= 1'b0;
        end else if (recv_cmd_success_done) begin
            done_valid_o <= 1'b1;
            done_fault_o <= 1'b0;
        end else if (recv_cmd_fault_done) begin
            done_valid_o <= 1'b1;
            done_fault_o <= 1'b1;
        end else if (done_valid_o && done_ready_i) begin
            done_valid_o <= 1'b0;
            done_fault_o <= 1'b0;
        end
    end

endmodule

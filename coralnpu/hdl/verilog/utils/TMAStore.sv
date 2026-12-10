/*
 * DTCM -> DDR Store 数据通路。
 * 一次执行一条命令，命令内最多 WRITE_OUTSTANDING_DEPTH 个 burst 等待 B 响应。
 * 源/目标行号和 stride 均以 64B 为单位，AXI 地址出口才恢复为字节地址。
 * 上游保证 rows、row_blocks 非零，地址范围合法；本模块不做非对齐拼接或尾字节掩码。
 * DDR 约定无错误，BRESP 不参与控制；仍须等待全部 B 响应才能报告完成。
 * TMA 顶层负责读取描述符、保存 RobAge 并转换 DTCM 基地址。
 */
module TMAStore #(
    parameter int AXI_ADDR_W              = 32,
    parameter int AXI_DATA_W              = 512,
    parameter int AXI_ID_W                = 1,
    parameter int WRITE_OUTSTANDING_DEPTH = 4
) (
    input  logic                         clk,
    input  logic                         rst_n,

    // 命令仅在 valid && ready 时锁存；完成通知被接收前不接收下一条命令。
    input  logic                         store_valid_i,
    output logic                         store_ready_o,
    input  logic [25:0]                  store_ddr_line_i,
    input  logic [25:0]                  store_ddr_stride_lines_i,
    input  logic [14:0]                  store_dtcm_line_i,
    input  logic [9:0]                   store_dtcm_stride_lines_i,
    // 两侧搬运相同的行数及每行块数，但各自的行跨度可以不同。
    input  logic [9:0]                   store_rows_i,
    input  logic [7:0]                   store_row_blocks_i,

    // 请求握手后下一拍返回完整 64B，返回端没有 ready，必须在发请求前预留空间。
    // 输出绝对行号，不在这里减 DTCM_BASE；背压期间请求地址保持不变。
    output logic                         dtcm_read_valid_o,
    input  logic                         dtcm_read_ready_i,
    output logic [14:0]                  dtcm_read_addr_o,
    input  logic                         dtcm_rvalid_i,
    input  logic [AXI_DATA_W-1:0]        dtcm_rdata_i,

    // 最后一笔 B 握手后报告完成，valid 保持至 done 握手；约定 DDR 不返回错误。
    output logic                         done_valid_o,
    input  logic                         done_ready_i,

    // AW 发 burst 地址，W 按 AW 顺序送数据，B 每个 burst 返回一次写响应。
    output logic                         m_axi_awvalid_o,
    input  logic                         m_axi_awready_i,
    output logic [AXI_ID_W-1:0]          m_axi_awid_o,
    output logic [AXI_ADDR_W-1:0]        m_axi_awaddr_o,
    output logic [7:0]                   m_axi_awlen_o,
    output logic [2:0]                   m_axi_awsize_o,
    output logic [1:0]                   m_axi_awburst_o,

    output logic                         m_axi_wvalid_o,
    input  logic                         m_axi_wready_i,
    output logic [AXI_DATA_W-1:0]        m_axi_wdata_o,
    output logic [AXI_DATA_W/8-1:0]      m_axi_wstrb_o,
    output logic                         m_axi_wlast_o,

    input  logic                         m_axi_bvalid_i,
    output logic                         m_axi_bready_o,
    input  logic [AXI_ID_W-1:0]          m_axi_bid_i,
    input  logic [1:0]                   m_axi_bresp_i
);

    // 数据 FIFO 只缓存 64B beat，不缓存整行或整条命令的数据。
    localparam int DATA_FIFO_DEPTH = 2;
    localparam int READ_COUNT_W = $clog2(DATA_FIFO_DEPTH + 1);
    localparam int OUT_COUNT_W = $clog2(WRITE_OUTSTANDING_DEPTH + 1);

    // AW 接受后保存源 DTCM 范围，后续 DTCM 读取按 AW 顺序进行。
    // {DTCM 绝对起始行, beat 数}。
    localparam int AW_CTX_DATA_W = 15 + 7;
    // W 上下文只保存 burst 的 beat 数。
    localparam int W_CTX_DATA_W = 7;

    // 地址生成侧可以领先于数据侧；上下文 FIFO 把旧 burst 的地址快照传给后级。
    logic command_active_q;
    logic cmd_fire;
    logic [25:0] ddr_row_base_q; // 当前逻辑行的 DDR 起点，不随行内拆 burst 改变。
    logic [25:0] ddr_line_q;
    logic [25:0] ddr_stride_q;
    logic [14:0] dtcm_row_base_q;
    logic [9:0] dtcm_stride_q;
    logic [9:0] rows_left_q;
    logic [7:0] row_blocks_q;
    logic [7:0] blocks_left_q;
    logic [7:0] block_offset_q; // 当前 burst 在该逻辑行内的 64B 块偏移。
    logic gen_active_q;

    logic [6:0] page_blocks;
    logic [6:0] segment_beats;
    logic segment_row_last;
    logic segment_command_last;
    logic [14:0] segment_dtcm_line;
    logic aw_fire;
    logic b_fire;
    // 从 AW 握手到 B 握手计数；即便 WLAST 已发送，该 burst 仍占在途槽。
    logic [OUT_COUNT_W-1:0] axi_outstanding_q;

    logic [AW_CTX_DATA_W-1:0] aw_ctx_data_in;
    logic [AW_CTX_DATA_W-1:0] aw_ctx_data_out;
    logic aw_ctx_full;
    logic aw_ctx_empty;
    logic aw_ctx_pop;
    logic [14:0] aw_ctx_dtcm_line;
    logic [6:0] aw_ctx_beats;

    // DTCM 源读取侧只持有正在读取的一个 burst，不跟随地址生成侧直接跳行。
    logic dtcm_active_q;
    logic [14:0] dtcm_line_q;
    logic [6:0] dtcm_beats_left_q;
    logic dtcm_read_fire;
    logic dtcm_burst_done;
    logic [READ_COUNT_W-1:0] read_reserved_q;

    logic [AXI_DATA_W-1:0] data_fifo_data_out;
    logic data_fifo_full;
    logic data_fifo_empty;
    logic data_fifo_push;
    logic w_fire;

    logic [W_CTX_DATA_W-1:0] w_ctx_data_in;
    logic [W_CTX_DATA_W-1:0] w_ctx_data_out;
    logic w_ctx_full;
    logic w_ctx_empty;
    logic w_ctx_pop;
    logic [6:0] w_ctx_beats;

    logic w_active_q;
    logic [6:0] w_burst_beats_q;
    logic [6:0] w_beat_index_q;
    logic [6:0] w_beat_index_p1;
    logic w_last;
    logic w_burst_done;

    logic done_valid_q;
    logic done_fire;

    // 0) 命令入口：命令队列和 RobAge 属于顶层，本模块只有当前命令上下文。
    assign store_ready_o = !command_active_q;
    assign cmd_fire = store_valid_i && store_ready_o;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            command_active_q <= 1'b0;
        end else if (cmd_fire) begin
            command_active_q <= 1'b1;
        end else if (done_fire) begin   // 命令写回完成
            command_active_q <= 1'b0;
        end
    end

    // 命令参数在整个搬运过程中保持不变。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ddr_stride_q <= '0;
            dtcm_stride_q <= '0;
            row_blocks_q <= '0;
        end else if (cmd_fire) begin
            ddr_stride_q <= store_ddr_stride_lines_i;
            dtcm_stride_q <= store_dtcm_stride_lines_i;
            row_blocks_q <= store_row_blocks_i;
        end
    end

    // 1) AW 地址生成：取当前逻辑行剩余块数和页内剩余块数的较小值。

    assign aw_fire = m_axi_awvalid_o && m_axi_awready_i;
    // 当前行剩余块数：行内扣除已接受的 burst，换行时重装，命令末尾保持原值。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            blocks_left_q <= '0;
        end else if (cmd_fire) begin
            blocks_left_q <= store_row_blocks_i;
        end else if (aw_fire) begin
            if (!segment_row_last) begin
                blocks_left_q <= blocks_left_q - {1'b0, segment_beats};
            end else if (rows_left_q != 10'd1) begin
                blocks_left_q <= row_blocks_q;
            end
        end
    end

    // 每个 DDR 页包含 64 个 64B 行；7 位能表示完整的 64 beat burst。
    assign page_blocks = 7'd64 - {1'b0, ddr_line_q[5:0]};
    assign segment_beats = blocks_left_q < {1'b0, page_blocks} ?
        {1'b0, blocks_left_q} : page_blocks;
    // 行尾只表示该 burst 覆盖当前行末尾，整条命令结束还需判断剩余行数。
    assign segment_row_last = {1'b0, blocks_left_q} == segment_beats;
    assign segment_command_last = segment_row_last && (rows_left_q == 10'd1);

    // 命令接收后开始生成 AW，最后一个 burst 的 AW 握手后停止。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            gen_active_q <= 1'b0;
        end else if (cmd_fire) begin
            gen_active_q <= 1'b1;
        end else if (aw_fire && segment_command_last) begin
            gen_active_q <= 1'b0;
        end
    end

    // AW 握手后才推进两侧行起点；源数据读取使用 FIFO 中的快照。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ddr_row_base_q <= '0;
            dtcm_row_base_q <= '0;
        end else if (cmd_fire) begin
            ddr_row_base_q <= store_ddr_line_i;
            dtcm_row_base_q <= store_dtcm_line_i;
        end else if (aw_fire && segment_row_last && rows_left_q != 10'd1) begin
            ddr_row_base_q <= ddr_row_base_q + ddr_stride_q;
            dtcm_row_base_q <= dtcm_row_base_q + dtcm_stride_q;
        end
    end

    // 待发 burst 的 DDR 绝对起始行号；AW 未握手时保持，行尾切换到下一逻辑行。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ddr_line_q <= '0;
        end else if (cmd_fire) begin
            ddr_line_q <= store_ddr_line_i;
        end else if (aw_fire) begin
            if (!segment_row_last) begin
                ddr_line_q <= ddr_line_q + {19'b0, segment_beats};
            end else if (rows_left_q != 10'd1) begin
                ddr_line_q <= ddr_row_base_q + ddr_stride_q;
            end
        end
    end

    // 满 4 笔时不再发 AW，必须等某个 B 返回释放槽位；不是等 WLAST 就释放。
    assign m_axi_awvalid_o = gen_active_q &&!aw_ctx_full &&
        (axi_outstanding_q < OUT_COUNT_W'(WRITE_OUTSTANDING_DEPTH));
    assign m_axi_awid_o = '0;
    assign m_axi_awaddr_o = AXI_ADDR_W'(ddr_line_q) << 6;
    // AXI 的 LEN 是 beat 数减一，SIZE=6 表示每 beat 2^6=64B，BURST=01 表示递增。
    assign m_axi_awlen_o = {1'b0, segment_beats} - 8'd1;
    assign m_axi_awsize_o = 3'd6;
    assign m_axi_awburst_o = 2'b01;

    assign segment_dtcm_line = dtcm_row_base_q + {7'b0, block_offset_q};
    // 行内块偏移：换行时归零，最后一行结束时保持原值。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            block_offset_q <= '0;
        end else if (cmd_fire) begin
            block_offset_q <= '0;
        end else if (aw_fire) begin
            if (!segment_row_last) begin
                block_offset_q <= block_offset_q + {1'b0, segment_beats};
            end else if (rows_left_q != 10'd1) begin
                block_offset_q <= '0;
            end
        end
    end

    // 剩余逻辑行数：行尾 AW 握手后递减，最后一行结束时保持原值。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rows_left_q <= '0;
        end else if (cmd_fire) begin
            rows_left_q <= store_rows_i;
        end else if (aw_fire && segment_row_last && rows_left_q != 10'd1) begin
            rows_left_q <= rows_left_q - 10'd1;
        end
    end

    // AW 被接收才登记上下文，不能因地址暂时出现在总线上就提前读取源数据。
    assign aw_ctx_data_in = {segment_dtcm_line, segment_beats};
    fifo #(
        .DATA_WIDTH (AW_CTX_DATA_W),
        .DEPTH      (WRITE_OUTSTANDING_DEPTH)
    ) u_store_aw_context_fifo (
        .clk        (clk),
        .rst_n      (rst_n),
        .wr_en_i    (aw_fire),
        .wr_data_i  (aw_ctx_data_in),
        .full_o     (aw_ctx_full),
        .rd_en_i    (aw_ctx_pop),
        .rd_data_o  (aw_ctx_data_out),
        .empty_o    (aw_ctx_empty)
    );
    assign aw_ctx_pop = (!dtcm_active_q || dtcm_burst_done) &&
        !aw_ctx_empty && !w_ctx_full;
    assign {aw_ctx_dtcm_line, aw_ctx_beats} = aw_ctx_data_out;

    // 2) 源数据读取：只有 AW 已握手的 burst 才读取 DTCM。
    // W 握手当拍释放一个预订槽，可同时发新读，保持连续供数。
    assign dtcm_read_valid_o = dtcm_active_q &&
        (read_reserved_q < READ_COUNT_W'(DATA_FIFO_DEPTH) || w_fire);
    assign dtcm_read_addr_o = dtcm_line_q;
    assign dtcm_read_fire = dtcm_read_valid_o && dtcm_read_ready_i;
    // 最后一个读请求握手即可切换下一 burst，不必等待其数据返回或 WLAST。
    assign dtcm_burst_done = dtcm_read_fire && (dtcm_beats_left_q == 7'd1);


    // 装载下一 burst 优先于旧 burst 的尾请求推进，支持尾请求握手当拍切换上下文。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            dtcm_active_q <= 1'b0;
        end else if (aw_ctx_pop) begin
            dtcm_active_q <= 1'b1;
        end else if (dtcm_burst_done) begin
            dtcm_active_q <= 1'b0;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            dtcm_line_q <= '0;
            dtcm_beats_left_q <= '0;
        end else if (aw_ctx_pop) begin
            dtcm_line_q <= aw_ctx_dtcm_line;
            dtcm_beats_left_q <= aw_ctx_beats;
        end else if (dtcm_read_fire && dtcm_beats_left_q != 7'd1) begin
            dtcm_line_q <= dtcm_line_q + 15'd1;
            dtcm_beats_left_q <= dtcm_beats_left_q - 7'd1;
        end
    end

    // 3) 数据缓冲：DTCM 返回无 ready，收到 rvalid 就入队；W 握手才出队。
    // read_reserved_q 包含已发出但尚未返回的读和 FIFO 中尚未发送的数据，避免返回溢出。
    assign data_fifo_push = dtcm_rvalid_i;
    fifo #(
        .DATA_WIDTH (AXI_DATA_W),
        .DEPTH      (DATA_FIFO_DEPTH)
    ) u_store_data_fifo (
        .clk        (clk),
        .rst_n      (rst_n),
        .wr_en_i    (data_fifo_push),
        .wr_data_i  (dtcm_rdata_i),
        .full_o     (data_fifo_full),
        .rd_en_i    (w_fire),
        .rd_data_o  (data_fifo_data_out),
        .empty_o    (data_fifo_empty)
    );

    // 4) W 发送：空闲或当前 WLAST 握手时装载下一 burst 的发送上下文。
    // 装载源读取上下文时，另存一份 W 上下文；源读取和 W 发送进度彼此独立。
    assign w_ctx_data_in = aw_ctx_beats;
    fifo #(
        .DATA_WIDTH (W_CTX_DATA_W),
        .DEPTH      (WRITE_OUTSTANDING_DEPTH)
    ) u_store_w_context_fifo (
        .clk        (clk),
        .rst_n      (rst_n),
        .wr_en_i    (aw_ctx_pop),
        .wr_data_i  (w_ctx_data_in),
        .full_o     (w_ctx_full),
        .rd_en_i    (w_ctx_pop),
        .rd_data_o  (w_ctx_data_out),
        .empty_o    (w_ctx_empty)
    );
    assign w_ctx_pop = (!w_active_q || w_burst_done) && !w_ctx_empty;
    assign w_ctx_beats = w_ctx_data_out;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            w_active_q <= 1'b0;
        end else if (w_ctx_pop) begin
            w_active_q <= 1'b1;
        end else if (w_burst_done) begin
            w_active_q <= 1'b0;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            w_burst_beats_q <= '0;
        end else if (w_ctx_pop) begin
            w_burst_beats_q <= w_ctx_beats;
        end
    end

    assign w_beat_index_p1 = w_beat_index_q + 7'd1;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            w_beat_index_q <= '0;
        end else if (w_ctx_pop) begin
            w_beat_index_q <= '0;
        end else if (w_fire && !w_burst_done) begin
            w_beat_index_q <= w_beat_index_p1;
        end
    end

    assign w_last = w_beat_index_p1 == w_burst_beats_q;
    assign w_burst_done = w_fire && w_last;
    assign m_axi_wvalid_o = w_active_q && !data_fifo_empty;
    assign m_axi_wdata_o = data_fifo_data_out;
    // 每拍均为完整 64B，不需要矩阵元素宽度或行尾有效字节数。
    assign m_axi_wstrb_o = '1;
    assign m_axi_wlast_o = w_last;
    assign w_fire = m_axi_wvalid_o && m_axi_wready_i;

    // 5) B 响应：WLAST 握手只表示数据发完，仍需等待 DDR 的 B 响应。
    // 合法 B 只会在对应 AW 和全部 W 被接收后返回，用 AW-B 计数判断是否有待收响应。
    assign m_axi_bready_o = (axi_outstanding_q != 0);
    assign b_fire = m_axi_bvalid_i && m_axi_bready_o;

    // 6) 所有 AW 已发出且仅剩一笔在途时，该 B 握手表示整条命令完成。

    assign done_valid_o = done_valid_q;


    assign done_fire = done_valid_q && done_ready_i;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            done_valid_q <= 1'b0;
        end else if (b_fire && !gen_active_q && (axi_outstanding_q == 1)) begin
            done_valid_q <= 1'b1;
        end else if (done_fire) begin
            done_valid_q <= 1'b0;
        end
    end

    // 预留数覆盖已发出的 DTCM 读，直到对应数据被 AXI W 接收。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            read_reserved_q <= '0;
        end else begin
            case ({dtcm_read_fire, w_fire})
                2'b10: read_reserved_q <= read_reserved_q + 1'b1;
                2'b01: read_reserved_q <= read_reserved_q - 1'b1;
                default: ;
            endcase
        end
    end

    // AW 和 B 同拍握手时在途数不变，两个独立事件不能分别覆盖计数寄存器。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            axi_outstanding_q <= '0;
        end else begin
            case ({aw_fire, b_fire})
                2'b10: axi_outstanding_q <= axi_outstanding_q + 1'b1;
                2'b01: axi_outstanding_q <= axi_outstanding_q - 1'b1;
                default: ;
            endcase
        end
    end

endmodule

// 将 C 累加器寄存器按 64B 分片写入本地 DTCM。
// 软件保证 base/stride 64B 对齐；末尾不足 64B 的分片由 byte mask 保护。
module MatrixDmaStore #(
    parameter int ROB_AGE_W = 7,
    parameter int REG_IDX = 2,
    parameter int CMD_QUEUE_DEPTH = 3,
    parameter logic [20:0] DTCM_BASE = 21'h010000
) (
    input  logic                     clk,
    input  logic                     rst_n,

    input  logic                     store_valid_i,
    output logic                     store_ready_o,
    input  logic [ROB_AGE_W-1:0]     store_rob_age_i,
    input  logic [REG_IDX-1:0]       store_reg_i,
    input  logic [1:0]               store_source_sel_i,
    input  logic [1:0]               store_elem_bytes_i,
    input  logic [20:0]              store_base_i,
    input  logic [15:0]              store_stride_i,
    input  logic [7:0]               store_rows_i,
    input  logic [7:0]               store_cols_i,

    output logic                     busy_o,
    output logic                     done_valid_o,
    input  logic                     done_ready_i,
    output logic [ROB_AGE_W-1:0]     done_rob_age_o,

    output logic                     matrix_rd_en_o,
    output logic [REG_IDX-1:0]       matrix_rd_reg_o,
    output logic [5:0]               matrix_rd_addr_o,
    output logic                     matrix_rd_nblock_o,
    output logic                     matrix_rd_half_o,
    output logic [1:0]               matrix_rd_source_sel_o,
    input  logic                     matrix_rd_valid_i,
    input  logic [511:0]             matrix_rd_data_i,
    output logic                     matrix_rd_ready_o,

    output logic                     dtcm_write_valid_o,
    input  logic                     dtcm_write_ready_i,
    output logic [13:0]              dtcm_write_addr_o,
    output logic [511:0]             dtcm_write_data_o,
    output logic [63:0]              dtcm_write_mask_o
);
    // 行长最多用 10 位表示；C SRAM 每次读写 64B。
    localparam int ROW_BYTES_W = 10;
    localparam int READ_CAPACITY = 4;
    localparam int READ_COUNT_W = $clog2(READ_CAPACITY + 1);
    localparam int CMD_W = ROB_AGE_W + REG_IDX + 2 + 15 + 10 + 8 + ROW_BYTES_W;
    localparam int META_W = 14 + 64 + 1;

    logic [CMD_W-1:0] cmd_write_data, cmd_data;
    logic cmd_full, cmd_empty, cmd_push, cmd_pop;
    logic [ROB_AGE_W-1:0] cmd_age;
    logic [REG_IDX-1:0] cmd_reg;
    logic [1:0] cmd_source_sel;
    logic [14:0] cmd_base;
    logic [9:0] cmd_stride;
    logic [7:0] cmd_rows;
    logic [ROW_BYTES_W-1:0] cmd_row_bytes;
    logic [ROW_BYTES_W-1:0] input_row_bytes;
    logic [14:0] cmd_local_base;

    logic active;
    logic [ROB_AGE_W-1:0] age_q;
    logic [REG_IDX-1:0] reg_q;
    logic [1:0] source_sel_q;
    logic [9:0] stride_q;
    logic [7:0] rows_q;
    logic [ROW_BYTES_W-1:0] row_bytes_q;
    logic [13:0] row_base_q;
    logic [5:0] read_row_q;
    logic [6:0] read_row_p1;
    logic [1:0] read_beat_q;
    logic [1:0] read_beat_p1;
    logic requests_done;
    logic [READ_COUNT_W-1:0] read_reserved_q;

    logic [9:0] beat_byte_offset;
    logic [ROW_BYTES_W-1:0] bytes_remaining;
    logic [63:0] request_mask;
    logic request_row_last, request_command_last, read_fire, write_fire;
    logic command_complete;
    logic [13:0] request_line_addr;

    logic [META_W-1:0] meta_fifo_data_in, meta_fifo_data_out;
    logic meta_fifo_full, meta_fifo_empty, meta_fifo_push, meta_fifo_pop;
    logic [13:0] meta_addr;
    logic [63:0] meta_mask;
    logic meta_command_last;

    logic [511:0] write_fifo_data;
    logic write_fifo_ready, write_fifo_valid;
    logic fifo_mode;

    integer byte_idx;

    // elem_bytes 是 log2(每元素字节数)，因此列数左移后得到一行字节数。
    // base 和 stride 按软件约定均 64B 对齐，入队时直接保存 64B 行号。
    assign input_row_bytes = {2'b0, store_cols_i} << store_elem_bytes_i;
    assign cmd_write_data = {store_rob_age_i, store_reg_i, store_source_sel_i,
                             store_base_i[20:6], store_stride_i[15:6],
                             store_rows_i, input_row_bytes};
    assign store_ready_o = !cmd_full;
    assign cmd_push = store_valid_i && store_ready_o;

    fifo #(
        .DATA_WIDTH(CMD_W),
        .DEPTH(CMD_QUEUE_DEPTH)
    ) command_fifo (
        .clk        (clk            ),
        .rst_n      (rst_n          ),
        .wr_en_i    (cmd_push       ),
        .wr_data_i  (cmd_write_data ),
        .full_o     (cmd_full       ),
        .rd_en_i    (cmd_pop        ),
        .rd_data_o  (cmd_data       ),
        .empty_o    (cmd_empty      )
    );

    // 完成通知等待上报时保留上下文，握手当拍允许启动下一条命令。
    assign cmd_pop = !active && !cmd_empty && (!done_valid_o || done_ready_i);
    // 将系统地址转换为 DTCM 内部的 64B 行号。
    assign cmd_local_base = cmd_base - DTCM_BASE[20:6];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            active <= 1'b0;
        end else if (cmd_pop) begin
            active <= 1'b1;
        end else if (command_complete) begin
            active <= 1'b0;
        end
    end

    assign {cmd_age, cmd_reg, cmd_source_sel, cmd_base, cmd_stride,
            cmd_rows, cmd_row_bytes} = cmd_data;

    // 当前命令上下文在取出命令时统一锁存。
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            age_q <= '0;
            reg_q <= '0;
            source_sel_q <= '0;
            stride_q <= '0;
            rows_q <= '0;
            row_bytes_q <= '0;
        end else if (cmd_pop) begin
            age_q <= cmd_age;
            reg_q <= cmd_reg;
            source_sel_q <= cmd_source_sel;
            stride_q <= cmd_stride;
            rows_q <= cmd_rows;
            row_bytes_q <= cmd_row_bytes;
        end
    end

    // 请求进度独立于当前命令上下文，只在读请求握手后推进。
    assign read_beat_p1 = read_beat_q + 1'b1;
    assign read_row_p1 = {1'b0, read_row_q} + 1'b1;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            read_row_q <= '0;
            read_beat_q <= '0;
        end else if (cmd_pop) begin
            read_row_q <= '0;
            read_beat_q <= '0;
        end else begin
            if (read_fire) begin
                if (request_row_last) begin
                    read_beat_q <= '0;
                    read_row_q <= read_row_p1[5:0];
                end else begin
                    read_beat_q <= read_beat_p1;
                end
            end
        end
    end

    // 剩余不超过 64B 时当前块为行尾，字节掩码保护尾块中的无效字节。
    assign request_row_last = bytes_remaining <= 10'd64;
    assign request_command_last = request_row_last && read_row_p1 == rows_q;
    assign request_line_addr = row_base_q + {{12{1'b0}}, read_beat_q};
    assign beat_byte_offset = {2'b0, read_beat_q, 6'b0};
    assign bytes_remaining = row_bytes_q - beat_byte_offset;
    always_comb begin
        request_mask = '0;
        for (byte_idx = 0; byte_idx < 64; byte_idx = byte_idx + 1)
            request_mask[byte_idx] = bytes_remaining > byte_idx;
    end

    // 行基址在每行最后一个读请求握手时按 stride 推进。
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            row_base_q <= '0;
        end else if (cmd_pop) begin
            row_base_q <= cmd_local_base[13:0];
        end else if (read_fire && request_row_last && !request_command_last) begin
            row_base_q <= row_base_q + stride_q;
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            requests_done <= 1'b0;
        end else if (cmd_pop) begin
            requests_done <= 1'b0;
        end else if (read_fire && request_command_last) begin
            requests_done <= 1'b1;
        end
    end

    assign read_fire = matrix_rd_en_o;
    assign write_fire = dtcm_write_valid_o && dtcm_write_ready_i;
    // 统计已发出但尚未完成 DTCM 写入的块数，读请求增加、写握手减少。
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            read_reserved_q <= '0;
        end else begin
            case ({read_fire, write_fire})
                2'b10: read_reserved_q <= read_reserved_q + 1'b1;
                2'b01: read_reserved_q <= read_reserved_q - 1'b1;
                default: begin end
            endcase
        end
    end

    // 四个额度覆盖 C SRAM 返回、格式转换、待读块及待写响应。
    // 转换级已有数据且 C 返回有效时，待写 FIFO 最多两块。
    // 此时至多一块尚未读出，同拍读写会选不同 SRAM 组。
    assign matrix_rd_en_o = active && !requests_done && !meta_fifo_full &&
                            (read_reserved_q < READ_CAPACITY || write_fire);
    assign matrix_rd_reg_o = reg_q;
    assign matrix_rd_addr_o = read_row_q;
    assign matrix_rd_nblock_o = read_beat_q[1];
    assign matrix_rd_half_o = read_beat_q[0];
    assign matrix_rd_source_sel_o = source_sel_q;


    // 元数据随 C 读请求入队，保留到 DTCM 写握手，与数据 FIFO 按顺序同步出队。
    // 多留一项，允许四块在途时在写出当拍补发下一次读取。
    assign meta_fifo_data_in = {request_line_addr, request_mask, request_command_last};
    assign meta_fifo_push = read_fire;

    fifo #(
        .DATA_WIDTH (META_W             ),
        .DEPTH      (READ_CAPACITY + 1  )
    ) read_metadata_fifo (
        .clk        (clk                ),
        .rst_n      (rst_n              ),
        .wr_en_i    (meta_fifo_push     ),
        .wr_data_i  (meta_fifo_data_in  ),
        .full_o     (meta_fifo_full     ),
        .rd_en_i    (meta_fifo_pop      ),
        .rd_data_o  (meta_fifo_data_out ),
        .empty_o    (meta_fifo_empty    )
    );
    assign meta_fifo_pop = write_fire;
    assign {meta_addr, meta_mask, meta_command_last} = meta_fifo_data_out;

    // ST_CT command dispatch/scheduling is added next; keep the existing ST_C path selected.
    assign fifo_mode = 1'b1;

    assign matrix_rd_ready_o = fifo_mode ?
                                (write_fifo_ready && !meta_fifo_empty) : 1'b1;

    transpose_buffer transpose_buffer (
        .clock                 (clk),
        .rst_n                 (rst_n),
        .fifo_mode_i           (fifo_mode),
        .fill_row_i            (read_row_q),
        .drain_column_i        (4'b0),
        .drain_row_block_i     (2'b0),
        .fifo_push_valid_i     (fifo_mode && matrix_rd_valid_i && !meta_fifo_empty),
        .fifo_push_ready_o     (write_fifo_ready),
        .write_valid_i         (!fifo_mode && matrix_rd_valid_i && !meta_fifo_empty),
        .write_buffer_i        (1'b0),
        .write_data_i          (matrix_rd_data_i),
        .read_valid_i          (!fifo_mode && !meta_fifo_empty),
        .read_ready_o          (),
        .read_buffer_i         (1'b0),
        .read_valid_o          (write_fifo_valid),
        .read_response_ready_i (!meta_fifo_empty && dtcm_write_ready_i),
        .read_data_o           (write_fifo_data)
    );

    // SRAM 响应和元数据队头在背压时保持，DTCM 接收后同时消费。
    assign dtcm_write_valid_o = write_fifo_valid && !meta_fifo_empty;
    assign dtcm_write_addr_o = meta_addr;
    assign dtcm_write_data_o = write_fifo_data;
    assign dtcm_write_mask_o = meta_mask;

    // 只有命令最后一块真正写入 DTCM 后才报告完成，并返回该命令的 ROB 年龄。
    assign command_complete = write_fire && meta_command_last;
    assign done_rob_age_o = age_q;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            done_valid_o <= 1'b0;
        end else if (command_complete) begin
            done_valid_o <= 1'b1;
        end else if (done_valid_o && done_ready_i) begin
            done_valid_o <= 1'b0;
        end
    end

    assign busy_o = active || !cmd_empty || !meta_fifo_empty ||
                    write_fifo_valid || (read_reserved_q != 0) || done_valid_o;

endmodule

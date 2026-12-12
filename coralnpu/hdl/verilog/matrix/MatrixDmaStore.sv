/*
* 将 C 累加器寄存器按 64B 分片写入本地 DTCM
* 软件保证 base/stride 64B 对齐
* 行尾空间按 64B 分配并允许覆盖 padding
* 当前默认 每个元素宽度为 32bit , 后续可扩展为 8/16/32bit
*/ 
module MatrixDmaStore #(
    parameter int ROB_AGE_W = 9,
    parameter int REG_IDX = 2,
    parameter int CMD_QUEUE_DEPTH = 3,
    parameter logic [20:0] DTCM_BASE = 21'h010000
) (
    input  logic                     clk,
    input  logic                     rst_n,

    input  logic                     store_valid_i,
    output logic                     store_ready_o,
    // 0: ST_C，1: ST_CT；rows/cols 均为源 C tile 的形状。
    input  logic                     store_transpose_i,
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
    output logic [511:0]             dtcm_write_data_o
);
    // 行长最多用 10 位表示；C SRAM 每次读写 64B。
    localparam int ROW_BYTES_W = 10;
    localparam int ST_READ_CAPACITY = 4;
    localparam int ST_READ_COUNT_W = $clog2(ST_READ_CAPACITY + 1);
    localparam int CMD_W = ROB_AGE_W + REG_IDX + 1 + 2 + 15 + 10 + 8 + ROW_BYTES_W;
    localparam int META_W = 14 + 1;

    logic [CMD_W-1:0] cmd_write_data, cmd_data;
    logic cmd_full, cmd_empty, cmd_push, cmd_pop;
    logic [ROB_AGE_W-1:0] cmd_age;
    logic [REG_IDX-1:0] cmd_reg;
    logic cmd_transpose;
    logic [1:0] cmd_source_sel;
    logic [14:0] cmd_base;
    logic [9:0] cmd_stride;
    logic [7:0] cmd_rows;
    logic [ROW_BYTES_W-1:0] cmd_row_bytes;
    logic [ROW_BYTES_W-1:0] input_row_bytes;
    logic [14:0] cmd_local_base;

    logic cmd_active;
    logic [ROB_AGE_W-1:0] age_q;
    logic [REG_IDX-1:0] reg_q;
    logic [1:0] source_sel_q;
    logic [9:0] stride_q;
    logic [7:0] rows_q;
    logic [ROW_BYTES_W-1:0] row_bytes_q;
    logic [13:0] dst_row_base_q;
    logic dst_row_advance;
    logic [1:0] dst_block_offset;
    logic [13:0] dst_request_line_addr;
    // source_ 为两种模式共用的 C Reg 读取坐标与结束标志。
    logic [5:0] source_read_row_q;
    logic [6:0] source_read_row_p1;
    logic [1:0] source_read_beat_q;
    logic [1:0] source_read_beat_p1;
    logic source_requests_done_q;
    logic [ST_READ_COUNT_W-1:0] st_read_reserved_q;

    logic [9:0] source_read_byte_offset;
    logic [ROW_BYTES_W-1:0] source_read_bytes_remaining;
    logic source_read_block_last, source_read_command_last, read_fire, write_fire;
    logic source_read_row_last;
    logic command_complete;

    logic [META_W-1:0] meta_fifo_data_in, meta_fifo_data_out;
    logic meta_fifo_full, meta_fifo_empty, meta_fifo_push, meta_fifo_pop;
    logic [13:0] meta_addr;
    logic meta_command_last;

    logic [511:0] buffer_read_data;
    logic buffer_read_valid;
    logic st_fifo_push_ready;
    logic fifo_mode;
    logic st_read_available, stt_source_read_available;
    // stt_ 仅用于转置；填充和读出分别使用 fill_ / drain_ 坐标。
    // 条带请求与格式转换返回分别计数，不能用已先行的请求坐标填 SRAM。
    logic [5:0] stt_fill_row_q;
    logic [6:0] stt_fill_row_p1;
    logic stt_fill_row_last, stt_fill_fire;
    logic stt_fill_buffer_q;
    logic [1:0] stt_buffer_busy_q;
    // 已填完且仍有待读块的条带；发完读请求后清除，但此时不释放 busy。
    logic [1:0] stt_buffer_ready_q;
    logic [1:0] stt_drain_stripe_q;
    logic [3:0] stt_drain_column_q;
    logic [1:0] stt_drain_row_block_q;
    logic [6:0] stt_drain_source_row_end;
    logic [6:0] stt_drain_global_column_p1;
    logic stt_drain_row_block_last, stt_drain_column_last;
    logic stt_drain_stripe_last, stt_drain_command_last;
    logic stt_drain_requests_done_q;
    logic stt_read_valid, stt_read_ready, stt_read_fire;
    logic buffer_response_ready;
    logic stt_response_buffer_q;
    logic stt_response_stripe_last_q;
    logic stt_write_fire;

    // elem_bytes 是 log2(每元素字节数)，因此列数左移后得到一行字节数。
    // base 和 stride 按软件约定均 64B 对齐，入队时直接保存 64B 行号。
    assign input_row_bytes = {2'b0, store_cols_i} << store_elem_bytes_i;
    assign cmd_write_data = {store_rob_age_i, store_reg_i, store_transpose_i, store_source_sel_i,
                             store_base_i[20:6], store_stride_i[15:6], store_rows_i, input_row_bytes};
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
    assign cmd_pop = !cmd_active && !cmd_empty && (!done_valid_o || done_ready_i);
    // 将系统地址转换为 DTCM 内部的 64B 行号。
    assign cmd_local_base = cmd_base - DTCM_BASE[20:6];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cmd_active <= 1'b0;
        end else if (cmd_pop) begin
            cmd_active <= 1'b1;
        end else if (command_complete) begin
            cmd_active <= 1'b0;
        end
    end

    assign {cmd_age, cmd_reg, cmd_transpose, cmd_source_sel,
            cmd_base, cmd_stride, cmd_rows, cmd_row_bytes} = cmd_data;

    // 模式随命令锁存，后续排队命令或输入端变化不会影响当前执行。
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fifo_mode <= 1'b0;
        end else if (cmd_pop) begin
            fifo_mode <= !cmd_transpose;
        end
    end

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

    // ST_C：行内块在内层；ST_CT：源行在内层，每轮读取一个 16 列条带。
    // rows/row_bytes 始终描述未转置的源 C tile。
    assign source_read_row_p1 = {1'b0, source_read_row_q} + 1'b1;
    assign source_read_row_last = source_read_row_p1 == rows_q;
    // 源矩阵行号 计算
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            source_read_row_q <= '0;
        end else if (cmd_pop) begin
            source_read_row_q <= '0;
        end else if (read_fire) begin
            if (!fifo_mode) begin
                source_read_row_q <= source_read_row_last ? 6'd0 : source_read_row_p1[5:0];
            end else if (source_read_block_last) begin
                source_read_row_q <= source_read_row_p1[5:0];
            end
        end
    end

    // 行内 64B 块号 计算
    assign source_read_beat_p1 = source_read_beat_q + 1'b1;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            source_read_beat_q <= '0;
        end else if (cmd_pop) begin
            source_read_beat_q <= '0;
        end else if (read_fire) begin
            if (fifo_mode) begin
                source_read_beat_q <= source_read_block_last ? 2'd0 : source_read_beat_p1;
            end else if (source_read_row_last) begin
                source_read_beat_q <= source_read_beat_p1;
            end
        end
    end

    // 剩余不超过 64B 时当前块为行尾；尾块仍完整写入 64B，覆盖 padding。
    assign source_read_block_last = source_read_bytes_remaining <= 10'd64;
    assign source_read_command_last = source_read_block_last && source_read_row_last;
    assign source_read_byte_offset = {2'b0, source_read_beat_q, 6'b0};
    assign source_read_bytes_remaining = row_bytes_q - source_read_byte_offset;

    // ST_C 读完一个源行、ST_CT 从转置 SRAM 读完一个源列后推进目标行基址。
    assign dst_row_advance = fifo_mode ?
        (read_fire && source_read_block_last && !source_read_command_last) :
        (stt_read_fire && stt_drain_row_block_last);

    // 两种模式发完源 C Reg 的所有读请求后置位，与转置 SRAM 读出结束标志独立。
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            source_requests_done_q <= 1'b0;
        end else if (cmd_pop) begin
            source_requests_done_q <= 1'b0;
        end else if (read_fire && source_read_command_last) begin
            source_requests_done_q <= 1'b1;
        end
    end

    assign read_fire = matrix_rd_en_o;
    assign write_fire = dtcm_write_valid_o && dtcm_write_ready_i;
    // ST_C 统计已发出但尚未完成 DTCM 写入的块数；ST_CT 改为预订整组 SRAM。
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st_read_reserved_q <= '0;
        end else begin
            case ({fifo_mode && read_fire, fifo_mode && write_fire})
                2'b10: st_read_reserved_q <= st_read_reserved_q + 1'b1;
                2'b01: st_read_reserved_q <= st_read_reserved_q - 1'b1;
                default: begin end
            endcase
        end
    end

    // 最后一行转换数据落入 SRAM 后，下一拍才允许读这个条带。
    // 最后一个读请求接受后，该条带不再发读；busy 仍保持，防止覆盖未消费的响应。
    generate
        for (genvar buffer_idx = 0; buffer_idx < 2; buffer_idx++) begin : gen_stripe_ready
            localparam logic BUFFER_INDEX = buffer_idx;
            // 预订发生在源读取开始时，释放必须等待最后一个 DTCM 写握手。
            always_ff @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    stt_buffer_busy_q[buffer_idx] <= 1'b0;
                end else if (cmd_pop) begin
                    stt_buffer_busy_q[buffer_idx] <= 1'b0;
                end else if (!fifo_mode && read_fire && source_read_row_q == 6'd0 &&
                             source_read_beat_q[0] == BUFFER_INDEX) begin
                    stt_buffer_busy_q[buffer_idx] <= 1'b1;
                end else if (stt_write_fire && stt_response_stripe_last_q &&
                             stt_response_buffer_q == BUFFER_INDEX) begin
                    stt_buffer_busy_q[buffer_idx] <= 1'b0;
                end
            end

            // 这组已填完，还有转置读请求需要发出
            always_ff @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    stt_buffer_ready_q[buffer_idx] <= 1'b0;
                end else if (cmd_pop) begin
                    stt_buffer_ready_q[buffer_idx] <= 1'b0;
                end else if (stt_fill_fire && stt_fill_row_last &&
                             stt_fill_buffer_q == BUFFER_INDEX) begin
                    stt_buffer_ready_q[buffer_idx] <= 1'b1;
                end else if (stt_read_fire && stt_drain_stripe_last &&
                             stt_drain_stripe_q[0] == BUFFER_INDEX) begin
                    stt_buffer_ready_q[buffer_idx] <= 1'b0;
                end
            end
        end
    endgenerate
    
    assign st_read_available = !meta_fifo_full &&
                               (st_read_reserved_q < ST_READ_CAPACITY || write_fire);
    // 在条带首个请求处预订整组 SRAM，随后的源行可以连续读取。
    // 条带最后一块写入 DTCM 后释放组，两组都占用时暂停新条带。
    assign stt_source_read_available = source_read_row_q != 6'd0 ||
                                             !stt_buffer_busy_q[source_read_beat_q[0]];
    assign matrix_rd_en_o = cmd_active && !source_requests_done_q &&
                            (fifo_mode ? st_read_available : stt_source_read_available);
    assign matrix_rd_reg_o = reg_q;
    assign matrix_rd_addr_o = source_read_row_q;
    assign matrix_rd_nblock_o = source_read_beat_q[1];
    assign matrix_rd_half_o = source_read_beat_q[0];
    assign matrix_rd_source_sel_o = source_sel_q;

    assign matrix_rd_ready_o = fifo_mode ?  (st_fifo_push_ready && !meta_fifo_empty) : 1'b1;
    
    assign stt_fill_fire = !fifo_mode && matrix_rd_valid_i && matrix_rd_ready_o;

    assign stt_fill_row_p1 = {1'b0, stt_fill_row_q} + 1'b1;
    assign stt_fill_row_last = stt_fill_row_p1 == rows_q;
    // 仅在转换后数据实际写入 SRAM 时推进，适应寄存器读延迟与转换流水。
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            stt_fill_row_q <= '0;
        end else if (cmd_pop) begin
            stt_fill_row_q <= '0;
        end else if (stt_fill_fire) begin
            stt_fill_row_q <= stt_fill_row_last ? 6'd0 : stt_fill_row_p1[5:0];
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            stt_fill_buffer_q <= 1'b0;
        end else if (cmd_pop) begin
            stt_fill_buffer_q <= 1'b0;
        end else if (stt_fill_fire && stt_fill_row_last) begin
            stt_fill_buffer_q <= !stt_fill_buffer_q;
        end
    end

    transpose_buffer transpose_buffer (
        .clock                 (clk),
        .rst_n                 (rst_n),
        .fifo_mode_i           (fifo_mode),
        .fill_row_i            (stt_fill_row_q),
        .drain_column_i        (stt_drain_column_q),
        .drain_row_block_i     (stt_drain_row_block_q),
        .fifo_push_valid_i     (fifo_mode && matrix_rd_valid_i && !meta_fifo_empty),
        .fifo_push_ready_o     (st_fifo_push_ready),
        .write_valid_i         (stt_fill_fire),
        .write_buffer_i        (stt_fill_buffer_q),
        .write_data_i          (matrix_rd_data_i),
        .read_valid_i          (stt_read_valid),
        .read_ready_o          (stt_read_ready),
        .read_buffer_i         (stt_drain_stripe_q[0]),
        .read_valid_o          (buffer_read_valid),
        .read_response_ready_i (buffer_response_ready),
        .read_data_o           (buffer_read_data)
    );

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            dst_row_base_q <= '0;
        end else if (cmd_pop) begin
            dst_row_base_q <= cmd_local_base[13:0];
        end else if (dst_row_advance) begin
            dst_row_base_q <= dst_row_base_q + stride_q;
        end
    end

    assign dst_block_offset = fifo_mode ? source_read_beat_q : stt_drain_row_block_q;
    assign dst_request_line_addr = dst_row_base_q + {12'b0, dst_block_offset};

    assign meta_fifo_data_in = {dst_request_line_addr,
                                fifo_mode ? source_read_command_last : stt_drain_command_last};
    assign meta_fifo_push = fifo_mode ? read_fire : stt_read_fire;

    fifo #(
        .DATA_WIDTH (META_W),
        .DEPTH      (ST_READ_CAPACITY + 1)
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
    assign {meta_addr, meta_command_last} = meta_fifo_data_out;

    assign stt_read_valid = cmd_active && !fifo_mode && !stt_drain_requests_done_q &&
                                  !meta_fifo_full && stt_buffer_ready_q[stt_drain_stripe_q[0]];
    assign stt_read_fire = stt_read_valid && stt_read_ready;

    assign stt_drain_source_row_end = ({5'b0, stt_drain_row_block_q} + 7'd1) << 4;
    assign stt_drain_row_block_last = {1'b0, stt_drain_source_row_end} >= rows_q;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            stt_drain_row_block_q <= '0;
        end else if (cmd_pop) begin
            stt_drain_row_block_q <= '0;
        end else if (stt_read_fire) begin
            stt_drain_row_block_q <= stt_drain_row_block_last ? 2'd0 :
                                          stt_drain_row_block_q + 1'b1;
        end
    end

    assign stt_drain_global_column_p1 = {1'b0, stt_drain_stripe_q, stt_drain_column_q} + 7'd1;
    assign stt_drain_column_last = {1'b0, stt_drain_global_column_p1} == row_bytes_q[9:2];
    assign stt_drain_stripe_last = stt_drain_row_block_last &&
                                        (stt_drain_column_q == 4'd15 || stt_drain_column_last);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            stt_drain_column_q <= '0;
        end else if (cmd_pop) begin
            stt_drain_column_q <= '0;
        end else if (stt_read_fire && stt_drain_row_block_last) begin
            stt_drain_column_q <= stt_drain_stripe_last ? 4'd0 :
                                       stt_drain_column_q + 1'b1;
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            stt_drain_stripe_q <= '0;
        end else if (cmd_pop) begin
            stt_drain_stripe_q <= '0;
        end else if (stt_read_fire && stt_drain_stripe_last) begin
            stt_drain_stripe_q <= stt_drain_stripe_q + 1'b1;
        end
    end

    assign stt_drain_command_last = stt_drain_row_block_last && stt_drain_column_last;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            stt_drain_requests_done_q <= 1'b0;
        end else if (cmd_pop) begin
            stt_drain_requests_done_q <= 1'b0;
        end else if (stt_read_fire && stt_drain_command_last) begin
            stt_drain_requests_done_q <= 1'b1;
        end
    end

    // 组释放信息只保存当前 SRAM 响应的一份，不占用元数据 FIFO 的每个槽位。
    // 只有旧响应被接收或响应槽为空时才能发新读，因此这里不会覆盖未消费的标志。
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            stt_response_buffer_q <= 1'b0;
            stt_response_stripe_last_q <= 1'b0;
        end else if (stt_read_fire) begin
            stt_response_buffer_q <= stt_drain_stripe_q[0];
            stt_response_stripe_last_q <= stt_drain_stripe_last;
        end
    end

    assign stt_write_fire = !fifo_mode && write_fire;
    assign buffer_response_ready = !meta_fifo_empty && dtcm_write_ready_i;

    // SRAM 响应和元数据队头在背压时保持，DTCM 接收后同时消费。
    assign dtcm_write_valid_o = buffer_read_valid && !meta_fifo_empty;
    assign dtcm_write_addr_o = meta_addr;
    assign dtcm_write_data_o = buffer_read_data;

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

    assign busy_o = cmd_active || !cmd_empty || !meta_fifo_empty ||
                    buffer_read_valid || (st_read_reserved_q != 0) || done_valid_o;

endmodule

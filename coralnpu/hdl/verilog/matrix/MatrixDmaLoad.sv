/*
    软件保证 base 和 stride 64B 对齐，stride >= row_bytes，行数非零，1 <= row_bytes <= 64。
*/

// 矩阵 LOAD：每个矩阵行从 DTCM 读取一次 64B，整行写入 AB 或 scale。
// 同时执行一条命令，后续命令保存在 FIFO；读请求与矩阵写入可重叠进行。
module MatrixDmaLoad #(
    parameter int ROB_AGE_W = 7,
    parameter int REG_IDX = 2,
    parameter int CMD_QUEUE_DEPTH = 3,
    // 将全局地址与此基址转换为 64B 行号后相减，得到 DTCM 内部行号。
    parameter logic [20:0] DTCM_BASE = 21'h010000
) (
    input  logic                     clk,
    input  logic                     rst_n,

    // 命令只在 valid && ready 时入队，接收后不再依赖输入端保持参数。
    input  logic                     load_valid_i,
    output logic                     load_ready_o,
    input  logic [ROB_AGE_W-1:0]     load_rob_age_i,
    input  logic [REG_IDX-1:0]       load_reg_i,
    input  logic                     load_ab_scale_sel_i,
    // 元素字节数的 log2 编码：0/1/2 对应 1/2/4B。
    input  logic [1:0]               load_elem_bytes_i,
    input  logic [20:0]              load_base_i,
    // stride 是相邻矩阵行起点之间的字节距离。
    input  logic [15:0]              load_stride_i,
    input  logic [7:0]               load_rows_i,
    input  logic [7:0]               load_cols_i,

    // 最后一次矩阵写入后保留完成通知，直到 done_valid && done_ready 握手。
    output logic                     busy_o,
    output logic                     done_valid_o,
    input  logic                     done_ready_i,
    output logic [ROB_AGE_W-1:0]     done_rob_age_o,

    // 矩阵写口无 ready，write enable 有效的时钟沿直接完成写入。
    // AB/scale 共用 data、reg、row，通过 dst_sel 选择目的位置。
    output logic                     ab_wr_en_o,
    output logic [REG_IDX-1:0]       ab_wr_reg_o,
    output logic [5:0]               ab_wr_row_o,
    output logic [511:0]             ab_wr_data_o,
    output logic                     ab_wr_dst_sel_o,

    // addr 是 DTCM 内部的 64B 行号，12 位覆盖 4096 行，共 256KiB。
    // 请求 valid && ready 时被接受，返回固定一拍，返回端没有 ready。
    output logic                     dtcm_read_valid_o,
    input  logic                     dtcm_read_ready_i,
    output logic [13:0]              dtcm_read_addr_o,
    input  logic                     dtcm_rvalid_i,
    input  logic [511:0]             dtcm_rdata_i
);

    localparam int ROW_BYTE_W = 7; // 每行 1~64B，7 位可表示 64。
    // base/stride 的低 6 位由软件保证为零，FIFO 只保存 64B 行地址和行间距。
    // 默认年龄宽度为 7、寄存器编号为 2 位时，每项为 49 位。
    localparam int CMD_W = ROB_AGE_W + REG_IDX + 1 + 15 + 10 + 8 + ROW_BYTE_W;

    // FIFO 写入命令与队头输出使用相同的字段布局。
    logic [CMD_W-1:0] cmd_write_data;
    // FIFO 队头的组合输出，cmd_pop 时锁存到当前执行上下文。
    logic [CMD_W-1:0] cmd_data;
    logic cmd_full, cmd_empty, cmd_push, cmd_pop;
    logic [ROB_AGE_W-1:0] cmd_age;
    logic [REG_IDX-1:0] cmd_reg;
    logic cmd_scale;
    logic [14:0] cmd_base;
    logic [9:0] cmd_stride;
    logic [7:0] cmd_rows;
    logic [ROW_BYTE_W-1:0] cmd_row_bytes, input_row_bytes;
    logic [14:0] cmd_local_base;

    // 当前执行上下文：从取出命令一直保留到最后一次矩阵写入。
    logic active;
    logic [ROB_AGE_W-1:0] age_q;
    logic [REG_IDX-1:0] reg_q;
    logic scale_q;
    logic [9:0] stride_q;
    logic [7:0] rows_q;
    logic [ROW_BYTE_W-1:0] row_bytes_q;

    // 请求端进度与写入端进度独立：请求发完不代表数据已经写入矩阵寄存器。
    // 按矩阵行读取，每行起点和 stride 均以 64B 为单位，不再拼接不同行的数据。
    logic requests_done;
    logic [13:0] read_line_q, next_row_base; // 当前/下一矩阵行的 DTCM 行号。
    logic [7:0] issue_rows_left;
    logic dtcm_read_fire, request_command_last;

    // 单级 64B 数据流水：矩阵写口无反压，每拍消费旧数据并接收新的返回。
    // 没有返回时有效位清零，将空拍传下去，避免重复写入旧数据。
    logic [511:0] data_q;
    logic data_valid_q;
    // 每份返回对应一个完整矩阵行，写入端只需记录行号。
    logic [7:0] receive_row;
    logic write_fire, command_complete;

    // 每行字节数 = 列数 * 元素字节数。上游负责将命令限制在合法矩阵尺寸内。
    assign input_row_bytes = load_cols_i[ROW_BYTE_W-1:0] << load_elem_bytes_i;
    assign load_ready_o = !cmd_full;
    assign cmd_push = load_valid_i && load_ready_o;
    assign cmd_write_data = {load_rob_age_i, load_reg_i, load_ab_scale_sel_i,
                             load_base_i[20:6], load_stride_i[15:6],
                             load_rows_i, input_row_bytes};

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

    // 未上报的完成通知不能被下一条命令覆盖；握手当拍即可启动下一条。
    assign cmd_pop = !active && !cmd_empty && (!done_valid_o || done_ready_i);
    // DTCM 基址也是 64B 对齐，直接在行地址上减去基址，不生成字节地址减法。
    assign cmd_local_base = cmd_base - DTCM_BASE[20:6];

    // active 只表示当前命令；FIFO 中的等待命令不计入 active。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            active <= 1'b0;
        end else if (cmd_pop) begin
            active <= 1'b1;
        end else if (command_complete) begin
            active <= 1'b0;
        end
    end

    assign {cmd_age, cmd_reg, cmd_scale, cmd_base, cmd_stride,
            cmd_rows, cmd_row_bytes} = cmd_data;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            age_q <= '0;
            reg_q <= '0;
            scale_q <= 1'b0;
            stride_q <= '0;
            rows_q <= '0;
            row_bytes_q <= '0;
        end else if (cmd_pop) begin
            age_q <= cmd_age;
            reg_q <= cmd_reg;
            scale_q <= cmd_scale;
            stride_q <= cmd_stride;
            rows_q <= cmd_rows;
            row_bytes_q <= cmd_row_bytes;
        end
    end

    // 每行只发一个请求，最后一行的请求即为整条命令的最后一次请求。
    assign request_command_last = issue_rows_left == 1;

    // 返回数据经一级寄存后必定写出，无需等待缓冲释放或预订槽位。
    assign dtcm_read_valid_o = active && !requests_done;
    assign dtcm_read_addr_o = read_line_q;
    assign dtcm_read_fire = dtcm_read_valid_o && dtcm_read_ready_i;

    // 新命令开始时清零；最后一次请求被接受后停止请求。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            requests_done <= 1'b0;
        end else if (cmd_pop) begin
            requests_done <= 1'b0;
        end else if (dtcm_read_fire && request_command_last) begin
            requests_done <= 1'b1;
        end
    end

    // 未完成请求的矩阵行数，只在请求握手后推进。
    // DTCM 读行号：每个请求握手后按 stride 前进到下一矩阵行。
    assign next_row_base = read_line_q + {2'b0, stride_q};
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            issue_rows_left <= '0;
            read_line_q <= '0;
        end else if (cmd_pop) begin
            issue_rows_left <= cmd_rows;
            read_line_q <= cmd_local_base[13:0];
        end else if (dtcm_read_fire) begin
            issue_rows_left <= issue_rows_left - 1'b1;
            read_line_q <= next_row_base;
        end
    end

    // 返回当拍先存入流水寄存器，下一拍写矩阵 SRAM；进度只随实际写入推进。
    assign write_fire = active && data_valid_q;
    assign command_complete = write_fire && receive_row == rows_q - 1'b1;

    // 同一时钟沿，矩阵 SRAM 采样更新前的 data_q，本寄存器装入下一份返回。
    // 大位宽数据不复位，由 data_valid_q 标记是否可用。
    always @(posedge clk) begin
        if (dtcm_rvalid_i) begin
            data_q <= dtcm_rdata_i;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            data_valid_q <= 1'b0;
        end else begin
            data_valid_q <= dtcm_rvalid_i;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            receive_row <= '0;
        end else if (cmd_pop) begin
            receive_row <= '0;
        end else if (write_fire) begin
            receive_row <= receive_row + 1'b1;
        end
    end

    assign ab_wr_en_o = write_fire;
    assign ab_wr_reg_o = reg_q;
    assign ab_wr_dst_sel_o = scale_q;
    assign ab_wr_row_o = receive_row[5:0];
    // 按当前约定整行写入 64B；超出有效矩阵尺寸的字节由 M/K/N 约束为不使用。
    assign ab_wr_data_o = data_q;
    /* 暂时保留尾部补零逻辑，当前不启用：
    generate
        for (genvar byte_idx = 0; byte_idx < 64; byte_idx++) begin : gen_tail_mask
            localparam logic [ROW_BYTE_W-1:0] BYTE_INDEX = byte_idx;

            assign ab_wr_data_o[byte_idx*8 +: 8] = BYTE_INDEX < row_bytes_q ?
                data_q[byte_idx*8 +: 8] : 8'b0;
        end
    endgenerate
    */

    // 最后一块在本时钟沿写入矩阵 SRAM，之后保持完成通知直到握手。
    // 只有写入结束才报告完成，不能以“读请求已发完”作为完成条件。
    assign done_rob_age_o = age_q;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            done_valid_o <= 1'b0;
        end else if (command_complete) begin
            done_valid_o <= 1'b1;
        end else if (done_valid_o && done_ready_i) begin
            done_valid_o <= 1'b0;
        end
    end

    // 覆盖等待、执行、读返回和完成通知阶段；busy 与能否继续入队相互独立。
    assign busy_o = active || !cmd_empty || cmd_push || data_valid_q || done_valid_o;
endmodule

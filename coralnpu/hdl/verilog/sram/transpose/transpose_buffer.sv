`timescale 1ns/1ps

// 两组独立的 64 x 64B 单端口 SRAM，总容量 8 KiB；不同组可以同拍读写。
// 集成 ST_C 的 4 项浅 FIFO，以及 ST_CT 的 bank 地址映射和数据重排。
// 条带遍历、组的分配/释放由上层控制；非 FIFO 模式下，上层避免同组读写冲突。
module transpose_buffer #(
    parameter logic [2:0] EMA_VALUE  = 3'b011,
    parameter logic [1:0] EMAW_VALUE = 2'b01
) (
`ifdef POWER_PINS
    inout wire          VDDCE,
    inout wire          VDDPE,
    inout wire          VSSE,
`endif
    input  wire         clock,
    input  wire         rst_n,

    // fifo_mode_i=1 使用浅 FIFO，fifo_mode_i=0 使用转置映射。
    // 切换模式前，必须取走全部缓存数据和未消费的读响应。
    input  wire         fifo_mode_i,
    // 转置坐标：源行 0..63、条带内源列 0..15、源行每 16 行分为一块。
    input  wire [5:0]   fill_row_i,
    input  wire [3:0]   drain_column_i,
    input  wire [1:0]   drain_row_block_i,
    // FIFO 用 fifo_push_valid/ready 入队；非 FIFO 用 write_valid 直接写入。
    input  wire         fifo_push_valid_i,
    output wire         fifo_push_ready_o,

    input  wire         write_valid_i,
    input  wire         write_buffer_i,
    input  wire [511:0] write_data_i,

    input  wire         read_valid_i,
    output wire         read_ready_o,
    input  wire         read_buffer_i,
    // 同步读响应没有额外数据寄存器，直接复用 SRAM 保持的 Q。
    output reg          read_valid_o,
    input  wire         read_response_ready_i,
    output wire [511:0] read_data_o
);
    reg [1:0] write_ptr_q;
    reg [1:0] read_ptr_q;
    // 已写入但尚未发起 SRAM 读取的块数，不包含 read_valid_o 对应的输出块。
    reg [2:0] fifo_pending_reads_q;
    reg read_buffer_q;
    reg [3:0] drain_column_q;
    wire [511:0] read_data_a;
    wire [511:0] read_data_b;
    wire [511:0] bank_read_data;
    wire [511:0] bank_write_data;
    wire [95:0] transpose_read_addr;
    wire [3:0] fill_column [0:15];
    wire [3:0] output_bank [0:15];
    wire [3:0] read_row_offset [0:15];
    wire response_stalled;
    wire read_fire;
    wire write_buffer;
    wire read_buffer;
    wire [95:0] write_bank_addr;
    wire [95:0] read_bank_addr;
    wire same_buffer_read;
    wire full;
    wire fifo_push_fire;
    wire write_fire;
    wire write_a;
    wire write_b;
    wire enable_a;
    wire enable_b;

    // 旧响应等待时禁止新读；旧响应被接收的同一拍允许发下一次读请求。
    assign response_stalled = read_valid_o && !read_response_ready_i;
    assign read_fire = !response_stalled && (fifo_mode_i ? fifo_pending_reads_q != 3'd0 : read_valid_i);

    // FIFO 四槽依次为 A[0]、B[0]、A[1]、B[1]：指针低位选组，高位选行。
    // FIFO 和转置填充均让 16 个 bank 同址访问；转置读出需各 bank 独立地址。
    assign write_buffer = fifo_mode_i ? write_ptr_q[0] : write_buffer_i;
    assign read_buffer = fifo_mode_i ? read_ptr_q[0] : read_buffer_i;
    assign write_bank_addr = fifo_mode_i ? {16{5'b0, write_ptr_q[1]}} : {16{fill_row_i}};
    assign read_bank_addr = fifo_mode_i ? {16{5'b0, read_ptr_q[1]}} : transpose_read_addr;

    // FIFO 同拍读写同组时读优先，写侧通过 fifo_push_ready_o 等待。
    assign same_buffer_read = read_fire && (read_ptr_q[0] == write_ptr_q[0]);
    assign full = fifo_pending_reads_q == 3'd4 || (fifo_pending_reads_q == 3'd3 && response_stalled);
    assign fifo_push_fire = fifo_push_valid_i && fifo_push_ready_o;
    assign fifo_push_ready_o = fifo_mode_i && !full && !same_buffer_read;
    assign read_ready_o = !fifo_mode_i && !response_stalled;

    assign write_fire = fifo_mode_i ? fifo_push_fire : write_valid_i;
    assign write_a = write_fire && !write_buffer;
    assign write_b = write_fire && write_buffer;
    assign enable_a = write_a || (read_fire && !read_buffer);
    assign enable_b = write_b || (read_fire && read_buffer);

    // C[r,c] 存在 bank=(r+c) mod 16、地址 r，16 个元素每拍并行写入。
    generate
        for (genvar lane = 0; lane < 16; lane++) begin : gen_transpose_map
            localparam logic [3:0] LANE = lane;
            // 写入 bank b 时取源列 c=b-r；4 位结果自然实现模 16 回绕。
            assign fill_column[lane] = LANE - fill_row_i[3:0];
            assign bank_write_data[lane*32 +: 32] = fifo_mode_i ?
                write_data_i[lane*32 +: 32] : write_data_i[fill_column[lane]*32 +: 32];

            // bank b 读取的源行为 16*行块号 + ((b-c) mod 16)。
            assign read_row_offset[lane] = LANE - drain_column_i;
            assign transpose_read_addr[lane*6 +: 6] = {drain_row_block_i, read_row_offset[lane]};

            // 输出 lane l 对应源行低 4 位 l，需从 bank=(l+c) mod 16 取数。
            assign output_bank[lane] = LANE + drain_column_q;
            assign read_data_o[lane*32 +: 32] = fifo_mode_i ?
                bank_read_data[lane*32 +: 32] : bank_read_data[output_bank[lane]*32 +: 32];
        end
    endgenerate

    assign bank_read_data = read_buffer_q ? read_data_b : read_data_a;

    // 这里只实例化两份物理存储；enable 关闭未访问的组，write 区分读写。
    transpose_64_64B #(
        .EMA_VALUE  (EMA_VALUE),
        .EMAW_VALUE (EMAW_VALUE)
    ) u_buffer_a (
`ifdef POWER_PINS
        .VDDCE(VDDCE), .VDDPE(VDDPE), .VSSE(VSSE),
`endif
        .clock     (clock),
        .enable    (enable_a),
        .write     (write_a),
        .bank_addr (write_a ? write_bank_addr : read_bank_addr),
        .wdata     (bank_write_data),
        .rdata     (read_data_a)
    );

    transpose_64_64B #(
        .EMA_VALUE  (EMA_VALUE),
        .EMAW_VALUE (EMAW_VALUE)
    ) u_buffer_b (
`ifdef POWER_PINS
        .VDDCE(VDDCE), .VDDPE(VDDPE), .VSSE(VSSE),
`endif
        .clock     (clock),
        .enable    (enable_b),
        .write     (write_b),
        .bank_addr (write_b ? write_bank_addr : read_bank_addr),
        .wdata     (bank_write_data),
        .rdata     (read_data_b)
    );

    // 写入握手推进写指针，SRAM 读请求被接受时推进读指针。
    always @(posedge clock or negedge rst_n) begin
        if (!rst_n) begin
            write_ptr_q <= '0;
        end else if (fifo_push_fire) begin
            write_ptr_q <= write_ptr_q + 1'b1;
        end
    end

    always @(posedge clock or negedge rst_n) begin
        if (!rst_n) begin
            read_ptr_q <= '0;
        end else if (fifo_mode_i && read_fire) begin
            read_ptr_q <= read_ptr_q + 1'b1;
        end
    end

    // 同拍写入/发读各一块时数量不变；实际向下游交付由响应 valid/ready 管理。
    always @(posedge clock or negedge rst_n) begin
        if (!rst_n) begin
            fifo_pending_reads_q <= '0;
        end else begin
            case ({fifo_push_fire, fifo_mode_i && read_fire})
                2'b10: fifo_pending_reads_q <= fifo_pending_reads_q + 1'b1;
                2'b01: fifo_pending_reads_q <= fifo_pending_reads_q - 1'b1;
                default: ;
            endcase
        end
    end

    // 列号随读请求锁存，避免下一拍请求坐标变化影响当前返回数据的重排。
    always @(posedge clock or negedge rst_n) begin
        if (!rst_n) begin
            drain_column_q <= '0;
        end else if (read_fire) begin
            drain_column_q <= drain_column_i;
        end
    end

    // 保存响应所属 SRAM 组；背压时 valid、组号和列号一起保持。
    always @(posedge clock or negedge rst_n) begin
        if (!rst_n) begin
            read_valid_o <= 1'b0;
            read_buffer_q <= 1'b0;
        end else begin
            if (read_fire) begin
                read_valid_o <= 1'b1;
                read_buffer_q <= read_buffer;
            end else if (read_valid_o && read_response_ready_i) begin
                read_valid_o <= 1'b0;
            end
        end
    end
endmodule

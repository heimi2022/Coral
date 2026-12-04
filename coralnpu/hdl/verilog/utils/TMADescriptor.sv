package tma_descriptor_pkg;
    localparam int TMA_DESCRIPTOR_BYTES = 64;
    localparam int TMA_DESCRIPTOR_BITS = TMA_DESCRIPTOR_BYTES * 8;
    localparam logic [31:0] TMA_CONTROL_DIRECTION_MASK = 32'h80000000;
    localparam logic [31:0] TMA_DDR_TO_DTCM = 32'd0;
    localparam logic [31:0] TMA_DTCM_TO_DDR = 32'd1;

    // 0x08：两侧 stride 仍为字节数，要求 64B 对齐。
    typedef struct packed {
        logic [15:0] dst_stride;
        logic [15:0] src_stride;
    } tma_strides_t;

    // 0x0c：行数和块数均为实际值；每行字节数 = {row_blocks, 6'b0}。
    typedef struct packed {
        logic direction;
        logic [15:0] rows;
        logic [14:0] row_blocks;
    } tma_shape_control_t;

    // 小端布局：src_base 位于最低地址，对应 DTCM rdata[31:0]。
    // packed struct 最后声明的字段位于低位，与 coral_tma.h 一致。
    typedef struct packed {
        logic [383:0] reserved;            // 0x10..0x3f：软件填零。
        tma_shape_control_t shape_control; // 0x0c：方向、行数和每行块数。
        tma_strides_t strides;             // 0x08：两个 16-bit 字节跨度。
        logic [31:0] dst_base;    // 0x04：目标字节地址。
        logic [31:0] src_base;    // 0x00：源字节地址。
    } tma_descriptor_t;
endpackage

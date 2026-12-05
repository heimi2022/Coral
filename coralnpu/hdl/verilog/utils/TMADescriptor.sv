package tma_descriptor_pkg;
    localparam int TMA_DESCRIPTOR_BYTES = 64;
    localparam int TMA_DESCRIPTOR_BITS = TMA_DESCRIPTOR_BYTES * 8;
    // 小端布局：两个 32bit 字段保存以 64B 为单位的值，高 6bit 保留为零。
    // packed struct 最后声明的字段位于低位，与 coral_tma.h 一致。
    typedef struct packed {
        logic [447:0] reserved;   // 0x08..0x3f：软件填零。
        logic [5:0] reserved_stride;
        logic [25:0] ddr_stride_lines; // 0x04：DDR 字节 stride >> 6。
        logic [5:0] reserved_base;
        logic [25:0] ddr_base_line;    // 0x00：DDR 绝对字节基地址 >> 6。
    } tma_descriptor_t;
endpackage

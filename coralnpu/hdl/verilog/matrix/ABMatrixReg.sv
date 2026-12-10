`timescale 1ns/1ps

// AB 矩阵寄存器文件：共 4 个寄存器，每个寄存器容量为 64 行 x 64B。
// 一个寄存器由两个 64 行 x 32B 的单端口 SRAM bank 组成。
//
// bank0 存低 32B，bank1 存高 32B；SRAM 地址直接使用逻辑行号 row[5:0]。
//
// 两个读口均为一拍延迟；单端口冲突的优先级为：DMA 写 > rd0 > rd1。
// rd0 读取指定逻辑行的一个 32B 半行，col=0 选择低 32B，col=1 选择高 32B。
module ABMatrixReg (
    input  logic         clk,
    input  logic         rst_n,

    // DMA 每次最多输入一行 64B。有效数据从 dma_wr_data_i[7:0] 开始放置；
    // 整行写入，未使用字节由上游定义，本模块不生成尾部掩码。
    input  logic         dma_wr_en_i,
    input  logic [1:0]   dma_wr_reg_i,
    input  logic [5:0]   dma_wr_row_i,
    input  logic [511:0] dma_wr_data_i,

    // rd0：读取一个逻辑行的 32B 半行。
    // rd0_addr_i[5:0] 直接作为 SRAM 地址。
    input  logic         rd0_en_i,
    input  logic [1:0]   rd0_reg_i,
    input  logic         rd0_col_i,
    input  logic [5:0]   rd0_addr_i,
    output logic         rd0_valid_o,
    output logic [255:0] rd0_data_o,

    // rd1_col_i 选择半行：0=低 32B，1=高 32B。
    input  logic         rd1_en_i,
    input  logic [1:0]   rd1_reg_i,
    input  logic         rd1_col_i,
    input  logic [5:0]   rd1_addr_i,
    output logic         rd1_valid_o,
    output logic [255:0] rd1_data_o
);

    localparam int BANK_COUNT   = 2;

    // bank_* 的第一维选择 4 个 AB 寄存器，第二维选择低/高半行 bank。
    logic [255:0] bank_q    [0:3][0:BANK_COUNT-1];
    logic         bank_cen  [0:3][0:BANK_COUNT-1];
    logic         bank_wen  [0:3][0:BANK_COUNT-1];
    logic [5:0]   bank_addr [0:3][0:BANK_COUNT-1];
    logic [255:0] bank_d    [0:3][0:BANK_COUNT-1];

    logic         rd0_accept_w;
    logic         rd1_accept_w;
    logic         rd0_dma_conflict_w;
    logic         rd1_dma_conflict_w;
    logic         rd01_conflict_w;
    logic [1:0]   rd0_reg_q;
    logic         rd0_bank_q;
    logic [1:0]   rd1_reg_q;
    logic         rd1_bank_q;

    integer reg_idx;
    integer bank_idx;

    // 保持寄存器级仲裁：DMA 写 > rd0 > rd1；不同寄存器可并行访问。
    assign rd0_dma_conflict_w = dma_wr_en_i && (dma_wr_reg_i == rd0_reg_i);
    assign rd1_dma_conflict_w = dma_wr_en_i && (dma_wr_reg_i == rd1_reg_i);
    assign rd01_conflict_w = rd0_en_i && (rd0_reg_i == rd1_reg_i);
    
    assign rd0_accept_w = rd0_en_i && !rd0_dma_conflict_w;
    assign rd1_accept_w = rd1_en_i && !rd1_dma_conflict_w && !rd01_conflict_w;

    always @* begin
        // 默认关闭全部 bank。CEN/WEN 均为低有效，CEN=1 表示 SRAM 空闲。
        for (reg_idx = 0; reg_idx < 4; reg_idx = reg_idx + 1) begin
            for (bank_idx = 0; bank_idx < BANK_COUNT; bank_idx = bank_idx + 1) begin
                bank_cen[reg_idx][bank_idx]  = 1'b1;
                bank_wen[reg_idx][bank_idx]  = 1'b1;
                bank_addr[reg_idx][bank_idx] = '0;
                bank_d[reg_idx][bank_idx]    = '0;
            end
        end

        // DMA 一拍写入低/高两个半行，两个 bank 共用完整的 6 位逻辑行号。
        if (dma_wr_en_i) begin
            for (bank_idx = 0; bank_idx < BANK_COUNT; bank_idx = bank_idx + 1) begin
                bank_cen[dma_wr_reg_i][bank_idx]  = 1'b0;
                bank_wen[dma_wr_reg_i][bank_idx]  = 1'b0;
                bank_addr[dma_wr_reg_i][bank_idx] = dma_wr_row_i;
                bank_d[dma_wr_reg_i][bank_idx]    = dma_wr_data_i[bank_idx * 256 +: 256];
            end
        end

        // 两个读口均由 col 选择一个 bank，地址不再拆分奇偶位。
        if (rd0_accept_w) begin
            bank_cen[rd0_reg_i][rd0_col_i]  = 1'b0;
            bank_wen[rd0_reg_i][rd0_col_i]  = 1'b1;
            bank_addr[rd0_reg_i][rd0_col_i] = rd0_addr_i;
        end

        if (rd1_accept_w) begin
            bank_cen[rd1_reg_i][rd1_col_i]  = 1'b0;
            bank_wen[rd1_reg_i][rd1_col_i]  = 1'b1;
            bank_addr[rd1_reg_i][rd1_col_i] = rd1_addr_i;
        end
    end

    genvar gen_reg_idx;
    genvar gen_bank_idx;
    generate
        for (gen_reg_idx = 0; gen_reg_idx < 4; gen_reg_idx = gen_reg_idx + 1) begin : g_ab_reg
            for (gen_bank_idx = 0; gen_bank_idx < BANK_COUNT; gen_bank_idx = gen_bank_idx + 1) begin : g_bank
                // 8 个 64 x 32B bank；每个 bank 由两颗 compiler 宏组成。
                AB_Reg_64_32B u_sram (
                    .Q    ( bank_q[gen_reg_idx][gen_bank_idx]    ),
                    .CLK  ( clk                                  ),
                    .CEN  ( bank_cen[gen_reg_idx][gen_bank_idx]  ),
                    .WEN  ( bank_wen[gen_reg_idx][gen_bank_idx]  ),
                    .A    ( bank_addr[gen_reg_idx][gen_bank_idx] ),
                    .D    ( bank_d[gen_reg_idx][gen_bank_idx]    )
                );
            end
        end
    endgenerate

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd0_valid_o      <= 1'b0;
            rd0_reg_q        <= '0;
            rd0_bank_q       <= '0;
            rd1_valid_o      <= 1'b0;
            rd1_reg_q        <= '0;
            rd1_bank_q       <= 1'b0;
        end else begin
            // SRAM 为同步读，保存寄存器号和半行选择，与返回数据对齐。
            rd0_valid_o <= rd0_accept_w;
            rd1_valid_o <= rd1_accept_w;
            if (rd0_accept_w) begin
                rd0_reg_q  <= rd0_reg_i;
                rd0_bank_q <= rd0_col_i;
            end
            if (rd1_accept_w) begin
                rd1_reg_q  <= rd1_reg_i;
                rd1_bank_q <= rd1_col_i;
            end
        end
    end

    always @* begin
        // rd0 直接输出单 bank 的 32B 数据。
        rd0_data_o = '0;
        if (rd0_valid_o) begin
            rd0_data_o = bank_q[rd0_reg_q][rd0_bank_q];
        end

        rd1_data_o = '0;
        if (rd1_valid_o) begin
            rd1_data_o = bank_q[rd1_reg_q][rd1_bank_q];
        end
    end

endmodule

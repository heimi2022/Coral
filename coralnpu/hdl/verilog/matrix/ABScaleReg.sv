`timescale 1ns/1ps

// AB 矩阵寄存器对应的 MXINT8 scale 寄存器文件。
//
// 共 4 个 scale reg，每个 reg 用触发器保存两个 K block，每个 K block 为 64B。
// 低 32B 保存 M/N 维度索引 0~31 的 scale，高 32B 保存索引 32~63。
//
// DMA 每次写入一个 K block 上最多 64 个连续 scale：
// 未使用字节由上游定义，本模块整组保存，不生成尾部掩码。
module ABScaleReg (
    input  logic         clk,
    input  logic         rst_n,

    input  logic         dma_wr_en_i,
    input  logic [1:0]   dma_wr_reg_i,
    input  logic         dma_wr_kblock_i,
    input  logic [511:0] dma_wr_data_i,

    // row_i 选择低/高 32B；每次读出完整的 32B，
    // 即 32 个连续的 8-bit scale。
    // kblock_i 选择低/高 K block；读请求接受后一拍返回。
    input  logic         rd0_en_i,
    input  logic [1:0]   rd0_reg_i,
    input  logic         rd0_row_i,
    input  logic         rd0_kblock_i,
    output logic         rd0_valid_o,
    output logic [255:0] rd0_scale_o,

    input  logic         rd1_en_i,
    input  logic [1:0]   rd1_reg_i,
    input  logic         rd1_row_i,
    input  logic         rd1_kblock_i,
    output logic         rd1_valid_o,
    output logic [255:0] rd1_scale_o
);

    logic [511:0] scale_data_q [0:3][0:1];
    logic [255:0] rd0_data_q;
    logic [255:0] rd1_data_q;

    logic rd0_dma_conflict_w;
    logic rd1_dma_conflict_w;
    logic rd01_conflict_w;
    logic rd0_accept_w;
    logic rd1_accept_w;

    // 保留原 SRAM 的仲裁规则：DMA 写目标 reg 时阻止该 reg 的读请求。
    // 两个读口访问同一个 reg、同一个
    // bank 时，rd0 优先；访问不同 reg 或不同 bank 时可以并行读取。
    assign rd0_dma_conflict_w = dma_wr_en_i && (dma_wr_reg_i == rd0_reg_i);
    assign rd1_dma_conflict_w = dma_wr_en_i && (dma_wr_reg_i == rd1_reg_i);
    assign rd01_conflict_w = rd0_en_i && rd1_en_i &&
                             (rd0_reg_i == rd1_reg_i) &&
                             (rd0_row_i == rd1_row_i);

    assign rd0_accept_w = rd0_en_i && !rd0_dma_conflict_w;
    assign rd1_accept_w = rd1_en_i && !rd1_dma_conflict_w && !rd01_conflict_w;

    generate
        for (genvar reg_idx = 0; reg_idx < 4; reg_idx++) begin : g_scale_reg
            for (genvar kblock = 0; kblock < 2; kblock++) begin : g_kblock
                // 每组有独立写使能；数据不复位，使用前由 DMA 加载。
                always @(posedge clk) begin
                    if (dma_wr_en_i && dma_wr_reg_i == 2'(reg_idx) &&
                        dma_wr_kblock_i == 1'(kblock))
                        scale_data_q[reg_idx][kblock] <= dma_wr_data_i;
                end
            end
        end
    endgenerate

    // 只复位有效位；数据通路保持与原同步 SRAM 相同的一拍读延迟。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd0_valid_o <= 1'b0;
            rd1_valid_o <= 1'b0;
        end else begin
            rd0_valid_o <= rd0_accept_w;
            rd1_valid_o <= rd1_accept_w;
        end
    end

    always @(posedge clk) begin
        if (rd0_accept_w)
            rd0_data_q <= rd0_row_i ? scale_data_q[rd0_reg_i][rd0_kblock_i][511:256] :
                                        scale_data_q[rd0_reg_i][rd0_kblock_i][255:0];
    end

    always @(posedge clk) begin
        if (rd1_accept_w)
            rd1_data_q <= rd1_row_i ? scale_data_q[rd1_reg_i][rd1_kblock_i][511:256] :
                                        scale_data_q[rd1_reg_i][rd1_kblock_i][255:0];
    end

    assign rd0_scale_o = rd0_valid_o ? rd0_data_q : 256'b0;
    assign rd1_scale_o = rd1_valid_o ? rd1_data_q : 256'b0;

endmodule

module MatrixDma #(
    parameter int ROB_AGE_W = 7,
    parameter int AXI_DATA_W = 512,
    parameter int REG_IDX_W  = 2,
    parameter logic [20:0] DTCM_BASE = 21'h010000
) (
    input  logic                     clk,
    input  logic                     rst_n,

    // Matrix commands: mem_store_i selects STORE, otherwise LOAD.
    input  logic                     mem_valid_i,
    output logic                     mem_ready_o,
    input  logic                     mem_store_i,
    input  logic [ROB_AGE_W-1:0]     mem_rob_age_i,
    input  logic [2:0]               mem_reg_i,
    input  logic                     mem_ab_scale_sel_i, // 0: AB matrix, 1: AB scale
    input  logic [1:0]               mem_elem_bytes_i,
    input  logic [31:0]              mem_base_i,
    input  logic [31:0]              mem_stride_i,
    input  logic [7:0]               mem_rows_i,
    input  logic [7:0]               mem_cols_i,

    // Generic matrix-register read port used by store operations.
    output logic                     matrix_rd_en_o,
    output logic [REG_IDX_W-1:0]     matrix_rd_reg_o,
    output logic [5:0]               matrix_rd_addr_o,
    output logic                     matrix_rd_nblock_o,
    output logic                     matrix_rd_half_o,
    output logic [1:0]               matrix_rd_source_sel_o,
    input  logic                     matrix_rd_valid_i,
    input  logic [AXI_DATA_W-1:0]    matrix_rd_data_i,

    output logic                     busy_o,
    output logic                     done_valid_o,
    output logic [ROB_AGE_W-1:0]     done_rob_age_o,

    // AB 数据/scale 寄存器整行写口。
    output logic                     ab_wr_en_o,
    output logic [REG_IDX_W-1:0]     ab_wr_reg_o,
    output logic [5:0]               ab_wr_row_o,
    output logic [AXI_DATA_W-1:0]    ab_wr_data_o,
    output logic                     ab_wr_dst_sel_o,

    // Matrix LOAD/STORE use independent DTCM read/write ports.
    output logic                     dtcm_read_valid_o,
    input  logic                     dtcm_read_ready_i,
    output logic [13:0]              dtcm_read_addr_o,
    input  logic                     dtcm_rvalid_i,
    input  logic [511:0]             dtcm_rdata_i,

    output logic                     dtcm_write_valid_o,
    input  logic                     dtcm_write_ready_i,
    output logic [13:0]              dtcm_write_addr_o,
    output logic [511:0]             dtcm_write_data_o,
    output logic [63:0]              dtcm_write_mask_o

);

    localparam int LOAD_CMD_QUEUE_DEPTH = 3;

    logic load_mem_ready_w;
    logic load_busy_w;
    logic load_done_valid_w;
    logic [ROB_AGE_W-1:0] load_done_rob_age_w;
    logic store_mem_ready_w;
    logic store_busy_w;
    logic store_done_valid_w;
    logic store_done_ready_w;
    logic [ROB_AGE_W-1:0] store_done_rob_age_w;
    logic [AXI_DATA_W-1:0] store_rd_data_w;
    logic store_rd_valid_w;
    logic store_rd_ready_w;
    logic store_rd_convert_c_q;
    logic store_cmd_valid_w;
    logic [1:0] store_cmd_source_sel_w;

    assign mem_ready_o = mem_store_i ? store_mem_ready_w : load_mem_ready_w;
    assign busy_o = load_busy_w || store_busy_w;
    assign done_valid_o = load_done_valid_w || store_done_valid_w;
    assign done_rob_age_o = load_done_valid_w ? load_done_rob_age_w : store_done_rob_age_w;
    // MatrixCore 优先接收 DMA 完成；同时完成时先上报 Load，Store 保持到下一拍。
    assign store_done_ready_w = !load_done_valid_w;
    MatrixDmaLoad #(
        .ROB_AGE_W              ( ROB_AGE_W            ),
        .REG_IDX                ( REG_IDX_W            ),
        .CMD_QUEUE_DEPTH        ( LOAD_CMD_QUEUE_DEPTH ),
        .DTCM_BASE              ( DTCM_BASE            )
    ) u_matrix_dma_load (
        .clk              ( clk                    ),
        .rst_n            ( rst_n                  ),
        .load_valid_i      ( mem_valid_i && !mem_store_i ),
        .load_ready_o      ( load_mem_ready_w       ),
        .load_rob_age_i    ( mem_rob_age_i          ),
        .load_reg_i        ( mem_reg_i[REG_IDX_W-1:0] ),
        .load_ab_scale_sel_i ( mem_ab_scale_sel_i   ),
        .load_elem_bytes_i ( mem_elem_bytes_i       ),
        .load_base_i       ( mem_base_i[20:0]       ),
        .load_stride_i     ( mem_stride_i[15:0]     ),
        .load_rows_i       ( mem_rows_i             ),
        .load_cols_i       ( mem_cols_i             ),
        .busy_o           ( load_busy_w             ),
        .done_valid_o     ( load_done_valid_w       ),
        .done_ready_i     ( 1'b1                    ),
        .done_rob_age_o   ( load_done_rob_age_w    ),
        .ab_wr_en_o       ( ab_wr_en_o             ),
        .ab_wr_reg_o      ( ab_wr_reg_o            ),
        .ab_wr_row_o      ( ab_wr_row_o            ),
        .ab_wr_data_o     ( ab_wr_data_o           ),
        .ab_wr_dst_sel_o  ( ab_wr_dst_sel_o        ),
        .dtcm_read_valid_o ( dtcm_read_valid_o     ),
        .dtcm_read_ready_i ( dtcm_read_ready_i     ),
        .dtcm_read_addr_o  ( dtcm_read_addr_o      ),
        .dtcm_rvalid_i     ( dtcm_rvalid_i         ),
        .dtcm_rdata_i      ( dtcm_rdata_i          )
    );

    // 矩阵读延迟固定一拍；来源跟随请求锁存，不能使用已切换的下一段上下文。
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            store_rd_convert_c_q <= 1'b0;
        else if (matrix_rd_en_o)
            store_rd_convert_c_q <= (matrix_rd_source_sel_o == 2'd2);
    end

    // 原始矩阵读返回先暂存和处理，再通过 ready/valid 送入 Store FIFO。
    MatrixReadDataProcess #(
        .DATA_W (AXI_DATA_W)
    ) u_store_read_data_process (
        .clk         (clk),
        .rst_n       (rst_n),
        .in_valid_i  (matrix_rd_valid_i),
        .in_ready_o  (),
        .in_data_i   (matrix_rd_data_i),
        .convert_c_i (store_rd_convert_c_q),
        .out_valid_o (store_rd_valid_w),
        .out_ready_i (store_rd_ready_w),
        .out_data_o  (store_rd_data_w)
    );

    assign store_cmd_valid_w = mem_valid_i && mem_store_i;
    // 0: AB, 1: AB scale, 2: C. mem_ab_scale_sel_i only selects AB/scale.
    assign store_cmd_source_sel_w = mem_reg_i[2] ? 2'd2 :
                                    (mem_ab_scale_sel_i ? 2'd1 : 2'd0);

    MatrixDmaStore #(
        .ROB_AGE_W              ( ROB_AGE_W                ),
        .REG_IDX                ( REG_IDX_W                ),
        .DTCM_BASE              ( DTCM_BASE                )
    ) u_matrix_dma_store (
        .clk                    ( clk                      ),
        .rst_n                  ( rst_n                    ),
        .store_valid_i          ( store_cmd_valid_w        ),
        .store_ready_o          ( store_mem_ready_w        ),
        .store_rob_age_i        ( mem_rob_age_i            ),
        .store_reg_i            ( mem_reg_i[REG_IDX_W-1:0] ),
        .store_source_sel_i     ( store_cmd_source_sel_w   ),
        .store_elem_bytes_i     ( mem_elem_bytes_i         ),
        .store_base_i           ( mem_base_i[20:0]         ),
        .store_stride_i         ( mem_stride_i[15:0]       ),
        .store_rows_i           ( mem_rows_i               ),
        .store_cols_i           ( mem_cols_i               ),
        .busy_o                 ( store_busy_w             ),
        .done_valid_o           ( store_done_valid_w       ),
        .done_ready_i           ( store_done_ready_w       ),
        .done_rob_age_o         ( store_done_rob_age_w     ),
        .matrix_rd_en_o         ( matrix_rd_en_o           ),
        .matrix_rd_reg_o        ( matrix_rd_reg_o          ),
        .matrix_rd_addr_o       ( matrix_rd_addr_o         ),
        .matrix_rd_nblock_o     ( matrix_rd_nblock_o       ),
        .matrix_rd_half_o       ( matrix_rd_half_o         ),
        .matrix_rd_source_sel_o ( matrix_rd_source_sel_o   ),
        .matrix_rd_valid_i      ( store_rd_valid_w         ),
        .matrix_rd_data_i       ( store_rd_data_w          ),
        .matrix_rd_ready_o      ( store_rd_ready_w         ),
        .dtcm_write_valid_o     ( dtcm_write_valid_o       ),
        .dtcm_write_ready_i     ( dtcm_write_ready_i       ),
        .dtcm_write_addr_o      ( dtcm_write_addr_o        ),
        .dtcm_write_data_o      ( dtcm_write_data_o        ),
        .dtcm_write_mask_o      ( dtcm_write_mask_o        )
    );

endmodule

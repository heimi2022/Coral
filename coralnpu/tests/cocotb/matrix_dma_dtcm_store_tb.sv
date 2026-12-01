`timescale 1ns/1ps

module matrix_dma_dtcm_store_tb;
    logic clk = 0;
    always #5 clk = !clk;

    logic rst_n = 0;
    logic mem_valid = 0;
    logic mem_store = 1;
    logic [6:0] rob_age = 7'd45;
    logic [2:0] reg_sel = 3'd6;
    logic [1:0] elem_bytes = 2'd2;
    logic [31:0] base = 32'h0001_0100;
    logic [31:0] stride = 32'd128;
    logic [7:0] rows = 2;
    logic [7:0] cols = 17;
    wire mem_ready, busy, done;
    wire [6:0] done_age;

    wire matrix_rd_en, matrix_rd_nblock, matrix_rd_half;
    wire [1:0] matrix_rd_reg, matrix_rd_source_sel;
    wire [5:0] matrix_rd_addr;
    logic matrix_rd_valid = 0;
    logic [511:0] matrix_rd_data = '0;

    wire dtcm_read_valid;
    wire [11:0] dtcm_read_addr;
    logic [511:0] dtcm_read_data = '0;
    logic dtcm_read_valid_i = 0;
    logic dtcm_read_ready = 0;
    wire dtcm_write_valid;
    wire [11:0] dtcm_write_addr;
    wire [511:0] dtcm_write_data;
    wire [63:0] dtcm_write_mask;
    logic dtcm_write_ready = 0;

    integer cycle = 0;
    integer read_requests = 0;
    integer writes = 0;
    integer completions = 0;
    logic was_stalled = 0;
    logic [587:0] stalled_payload;

    MatrixDma dut (
        .clk(clk), .rst_n(rst_n),
        .mem_valid_i(mem_valid), .mem_ready_o(mem_ready), .mem_store_i(mem_store),
        .mem_rob_age_i(rob_age), .mem_reg_i(reg_sel), .mem_ab_scale_sel_i(1'b0),
        .mem_elem_bytes_i(elem_bytes), .mem_base_i(base), .mem_stride_i(stride),
        .mem_rows_i(rows), .mem_cols_i(cols),
        .matrix_rd_en_o(matrix_rd_en), .matrix_rd_reg_o(matrix_rd_reg),
        .matrix_rd_addr_o(matrix_rd_addr), .matrix_rd_nblock_o(matrix_rd_nblock),
        .matrix_rd_half_o(matrix_rd_half), .matrix_rd_source_sel_o(matrix_rd_source_sel),
        .matrix_rd_valid_i(matrix_rd_valid), .matrix_rd_data_i(matrix_rd_data),
        .busy_o(busy), .done_valid_o(done),
        .done_rob_age_o(done_age),
        .ab_wr_en_o(), .ab_wr_reg_o(), .ab_wr_row_o(), .ab_wr_data_o(), .ab_wr_dst_sel_o(),
        .dtcm_read_valid_o(dtcm_read_valid), .dtcm_read_ready_i(dtcm_read_ready),
        .dtcm_read_addr_o(dtcm_read_addr), .dtcm_rvalid_i(dtcm_read_valid_i),
        .dtcm_rdata_i(dtcm_read_data),
        .dtcm_write_valid_o(dtcm_write_valid), .dtcm_write_ready_i(dtcm_write_ready),
        .dtcm_write_addr_o(dtcm_write_addr), .dtcm_write_data_o(dtcm_write_data),
        .dtcm_write_mask_o(dtcm_write_mask)
    );

    function automatic [511:0] custom_line_pattern(input integer row, input integer beat);
        logic [511:0] value;
        for (integer i = 0; i < 16; i = i + 1)
            value[i*32 +: 32] = 32'h7e00_0000 | (row * 32 + beat * 16 + i);
        return value;
    endfunction

    function automatic [511:0] line_pattern(input integer row, input integer beat);
        logic [511:0] value;
        for (integer i = 0; i < 16; i = i + 1)
            value[i*32 +: 32] = 32'h3f00_0000 | (row * 32 + beat * 16 + i);
        return value;
    endfunction

    always @(posedge clk) begin
        if (!rst_n) begin
            matrix_rd_valid <= 1'b0;
            cycle <= 0;
        end else begin
            cycle <= cycle + 1;
            matrix_rd_valid <= matrix_rd_en;
            if (matrix_rd_en) begin
                if (matrix_rd_reg != 2 || matrix_rd_source_sel != 2 ||
                    matrix_rd_addr != ((read_requests % 4) / 2) ||
                    matrix_rd_nblock != 0 || matrix_rd_half != ((read_requests % 4) % 2))
                    $fatal(1, "C register read address/select mismatch request=%0d", read_requests);
                matrix_rd_data <= custom_line_pattern(
                    (read_requests / 4) * 2 + ((read_requests % 4) / 2),
                    (read_requests % 4) % 2);
                read_requests <= read_requests + 1;
            end

            dtcm_write_ready <= (cycle % 5 != 1 && cycle % 7 != 2);
            if (was_stalled) begin
                if (!dtcm_write_valid ||
                    {dtcm_write_addr, dtcm_write_mask, dtcm_write_data} !== stalled_payload)
                    $fatal(1, "DTCM write payload changed under backpressure");
            end
            if (dtcm_write_valid && !dtcm_write_ready) begin
                stalled_payload <= {dtcm_write_addr, dtcm_write_mask, dtcm_write_data};
                was_stalled <= 1'b1;
            end else begin
                was_stalled <= 1'b0;
            end

            if (dtcm_write_valid && dtcm_write_ready) begin
                if (writes >= 8) $fatal(1, "too many DTCM writes");
                if (dtcm_write_addr != (writes < 4 ? 12'd4 + writes : 12'd8 + writes - 4))
                    $fatal(1, "DTCM address mismatch write=%0d addr=%0d", writes, dtcm_write_addr);
                if (dtcm_write_data !== line_pattern(
                    (writes / 4) * 2 + ((writes % 4) / 2), (writes % 4) % 2))
                    $fatal(1, "DTCM data mismatch write=%0d got=%h expected=%h",
                           writes, dtcm_write_data,
                           line_pattern((writes / 4) * 2 + ((writes % 4) / 2), (writes % 4) % 2));
                if ((writes % 2) == 0 && dtcm_write_mask !== 64'hffff_ffff_ffff_ffff)
                    $fatal(1, "full-line write mask mismatch write=%0d", writes);
                if ((writes % 2) == 1 && dtcm_write_mask !== 64'h0000_0000_0000_000f)
                    $fatal(1, "tail write mask mismatch write=%0d mask=%h", writes, dtcm_write_mask);
                writes <= writes + 1;
            end

            if (done) begin
                if (done_age != (completions == 0 ? 7'd45 : 7'd46) ||
                    writes + (dtcm_write_valid && dtcm_write_ready) !=
                        ((completions == 0) ? 4 : 8))
                    $fatal(1, "completion mismatch age=%0d writes=%0d", done_age, writes);
                if (completions == 0 && read_requests != 4)
                    $fatal(1, "next Store started before prior completion was reported");
                completions <= completions + 1;
            end
        end
    end

    initial begin
        repeat (3) @(negedge clk);
        rst_n = 1;
        @(negedge clk);
        mem_valid = 1;
        do @(posedge clk); while (!mem_ready);
        @(negedge clk);
        mem_valid = 0;

        base = 32'h0001_0200;
        rob_age = 7'd46;
        mem_valid = 1;
        do @(posedge clk); while (!mem_ready);
        @(negedge clk);
        mem_valid = 0;

        repeat (300) begin
            @(negedge clk);
            if (completions == 2) begin
                if (read_requests != 8 || writes != 8 || busy)
                    $fatal(1, "unexpected final counts reads=%0d writes=%0d busy=%b",
                           read_requests, writes, busy);
                $display("PASS Matrix DMA DTCM STORE commands=2 reads=%0d writes=%0d",
                         read_requests, writes);
                $finish;
            end
        end
        $fatal(1, "timeout reads=%0d writes=%0d completions=%0d", read_requests, writes, completions);
    end
endmodule

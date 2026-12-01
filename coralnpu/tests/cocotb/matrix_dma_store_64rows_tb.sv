`timescale 1ns/1ps

module matrix_dma_store_64rows_tb;
    logic clk = 0;
    always #5 clk = !clk;
    logic rst_n = 0, valid = 0, read_valid = 0;
    wire ready, busy, done, read_en, read_ready, write_valid;
    wire [6:0] done_age;
    wire [5:0] read_row;
    wire [11:0] write_addr;
    wire [63:0] write_mask;
    integer reads = 0, writes = 0, completions = 0;

    MatrixDmaStore dut (
        .clk(clk), .rst_n(rst_n),
        .store_valid_i(valid), .store_ready_o(ready), .store_rob_age_i(7'd35),
        .store_reg_i(2'd0), .store_source_sel_i(2'd2), .store_elem_bytes_i(2'd2),
        .store_base_i(20'h10000), .store_stride_i(16'd64),
        .store_rows_i(8'd64), .store_cols_i(8'd16),
        .busy_o(busy), .done_valid_o(done), .done_ready_i(1'b1), .done_rob_age_o(done_age),
        .matrix_rd_en_o(read_en), .matrix_rd_reg_o(), .matrix_rd_addr_o(read_row),
        .matrix_rd_nblock_o(), .matrix_rd_half_o(), .matrix_rd_source_sel_o(),
        .matrix_rd_valid_i(read_valid), .matrix_rd_data_i(512'b0),
        .matrix_rd_ready_o(read_ready),
        .dtcm_write_valid_o(write_valid), .dtcm_write_ready_i(1'b1),
        .dtcm_write_addr_o(write_addr), .dtcm_write_data_o(), .dtcm_write_mask_o(write_mask)
    );

    always @(posedge clk) begin
        if (!rst_n) begin
            read_valid <= 0;
        end else begin
            if (read_valid && !read_ready)
                $fatal(1, "Read response stalled in test model");
            read_valid <= read_en;
            if (read_en) begin
                if (reads >= 64 || read_row !== reads[5:0])
                    $fatal(1, "Unexpected matrix read row=%0d reads=%0d", read_row, reads);
                reads <= reads + 1;
            end
            if (write_valid) begin
                if (writes >= 64 || write_addr !== writes || write_mask !== {64{1'b1}})
                    $fatal(1, "Unexpected DTCM write addr=%0d writes=%0d", write_addr, writes);
                writes <= writes + 1;
            end
            if (done) begin
                if (done_age !== 7'd35 || reads != 64 || writes != 64 || completions != 0)
                    $fatal(1, "Invalid completion age=%0d reads=%0d writes=%0d", done_age, reads, writes);
                completions <= completions + 1;
            end
        end
    end

    initial begin
        repeat (3) @(negedge clk);
        rst_n = 1;
        @(negedge clk);
        valid = 1;
        do @(posedge clk); while (!ready);
        @(negedge clk);
        valid = 0;
        wait (completions == 1);
        repeat (4) @(negedge clk);
        if (busy || done || reads != 64 || writes != 64 || completions != 1)
            $fatal(1, "Store did not drain after 64 rows");
        $display("PASS MatrixDmaStore 64 rows reads=%0d writes=%0d", reads, writes);
        $finish;
    end

    initial begin
        #20000;
        $fatal(1, "Timeout reads=%0d writes=%0d completions=%0d", reads, writes, completions);
    end
endmodule

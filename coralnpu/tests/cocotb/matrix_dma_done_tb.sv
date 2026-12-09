`timescale 1ns/1ps

module matrix_dma_done_tb;
    parameter bit STANDALONE_STORE = 0;
    parameter bit TRANSPOSE = 0;

    logic clk = 0;
    always #5 clk = !clk;
    logic rst_n = 0;
    logic mem_valid = 0, mem_store = 1;
    logic [6:0] age = 0;
    logic [31:0] base = 0;
    wire mem_ready, busy, done;
    wire [6:0] done_age;
    logic done_ready = 0;

    wire matrix_rd_en;
    wire [5:0] matrix_rd_addr;
    wire matrix_rd_nblock, matrix_rd_half;
    logic matrix_rd_valid = 0;
    wire ab_wr_en;
    wire [511:0] ab_wr_data;
    wire dtcm_read_valid;
    wire [11:0] dtcm_read_addr;
    logic dtcm_rvalid = 0;
    wire dtcm_write_valid;
    wire [11:0] dtcm_write_addr;
    wire [511:0] dtcm_write_data;
    logic dtcm_write_ready = 0;

    integer reads = 0, writes = 0, completions = 0, collisions = 0;
    logic seen_load = 0, seen_store0 = 0, seen_store1 = 0;
    logic store_stalled_q = 0;

    generate
        if (STANDALONE_STORE) begin : standalone
            assign ab_wr_en = 1'b0;
            assign ab_wr_data = '0;
            assign dtcm_read_valid = 1'b0;
            assign dtcm_read_addr = '0;
            MatrixDmaStore dut (
                .store_transpose_i(TRANSPOSE),
                .clk(clk), .rst_n(rst_n),
                .store_valid_i(mem_valid), .store_ready_o(mem_ready),
                .store_rob_age_i(age), .store_reg_i(2'd2), .store_source_sel_i(2'd2),
                .store_elem_bytes_i(2'd2), .store_base_i(base[19:0]),
                .store_stride_i(16'd64), .store_rows_i(8'd1), .store_cols_i(TRANSPOSE ? 8'd1 : 8'd16),
                .busy_o(busy), .done_valid_o(done), .done_ready_i(done_ready),
                .done_rob_age_o(done_age),
                .matrix_rd_en_o(matrix_rd_en), .matrix_rd_reg_o(),
                .matrix_rd_addr_o(matrix_rd_addr), .matrix_rd_nblock_o(matrix_rd_nblock),
                .matrix_rd_half_o(matrix_rd_half), .matrix_rd_source_sel_o(),
                .matrix_rd_valid_i(matrix_rd_valid), .matrix_rd_data_i(512'b0),
                .matrix_rd_ready_o(),
                .dtcm_write_valid_o(dtcm_write_valid), .dtcm_write_ready_i(dtcm_write_ready),
                .dtcm_write_addr_o(dtcm_write_addr), .dtcm_write_data_o(dtcm_write_data)
            );
        end else begin : combined
            MatrixDma dut (
                .mem_transpose_i(TRANSPOSE && mem_store),
                .clk(clk), .rst_n(rst_n),
                .mem_valid_i(mem_valid), .mem_ready_o(mem_ready), .mem_store_i(mem_store),
                .mem_rob_age_i(age), .mem_reg_i(mem_store ? 3'd6 : 3'd0),
                .mem_ab_scale_sel_i(1'b0), .mem_elem_bytes_i(2'd2),
                .mem_base_i(base), .mem_stride_i(32'd64),
                .mem_rows_i(8'd1), .mem_cols_i(TRANSPOSE && mem_store ? 8'd1 : 8'd16),
                .matrix_rd_en_o(matrix_rd_en), .matrix_rd_reg_o(),
                .matrix_rd_addr_o(matrix_rd_addr), .matrix_rd_nblock_o(matrix_rd_nblock),
                .matrix_rd_half_o(matrix_rd_half), .matrix_rd_source_sel_o(),
                .matrix_rd_valid_i(matrix_rd_valid), .matrix_rd_data_i(512'b0),
                .busy_o(busy), .done_valid_o(done), .done_rob_age_o(done_age),
                .ab_wr_en_o(ab_wr_en), .ab_wr_reg_o(), .ab_wr_row_o(),
                .ab_wr_data_o(ab_wr_data), .ab_wr_dst_sel_o(),
                .dtcm_read_valid_o(dtcm_read_valid), .dtcm_read_ready_i(1'b1),
                .dtcm_read_addr_o(dtcm_read_addr), .dtcm_rvalid_i(dtcm_rvalid),
                .dtcm_rdata_i({512{1'b1}}),
                .dtcm_write_valid_o(dtcm_write_valid), .dtcm_write_ready_i(dtcm_write_ready),
                .dtcm_write_addr_o(dtcm_write_addr), .dtcm_write_data_o(dtcm_write_data)
            );

            always @(posedge clk) begin
                if (rst_n) begin
                    if (dut.load_done_valid_w && dut.store_done_valid_w) begin
                        if (done_age !== 7'd17 || dut.store_done_ready_w)
                            $fatal(1, "Simultaneous completion did not select Load first");
                        collisions <= collisions + 1;
                    end
                    if (store_stalled_q && (!done || done_age !== 7'd45))
                        $fatal(1, "Store completion was lost after collision");
                    store_stalled_q <= dut.store_done_valid_w && !dut.store_done_ready_w;
                end
            end
        end
    endgenerate

    // SRAM read responses arrive one cycle after their requests.
    always @(posedge clk) begin
        matrix_rd_valid <= rst_n && matrix_rd_en;
        dtcm_rvalid <= rst_n && dtcm_read_valid;
        if (rst_n) begin
            if (matrix_rd_en) begin
                if (matrix_rd_addr !== 0 || matrix_rd_nblock || matrix_rd_half)
                    $fatal(1, "Unexpected matrix read location");
                reads <= reads + 1;
            end
            if (dtcm_read_valid && dtcm_read_addr !== 12'd32)
                $fatal(1, "Load address mismatch");
            if (ab_wr_en && ab_wr_data !== {512{1'b1}})
                $fatal(1, "Load data mismatch");
            if (dtcm_write_valid && dtcm_write_ready) begin
                if (writes >= 2 || dtcm_write_addr !== (writes == 0 ? 12'd4 : 12'd8) ||
                    (TRANSPOSE ? dtcm_write_data[31:0] !== 32'b0 : dtcm_write_data !== 512'b0))
                    $fatal(1, "Store payload/count mismatch write=%0d", writes);
                writes <= writes + 1;
            end
            if (done && (!STANDALONE_STORE || done_ready)) begin
                case (done_age)
                    7'd17: begin
                        if (STANDALONE_STORE || seen_load || completions != 0)
                            $fatal(1, "Unexpected/duplicate Load completion");
                        seen_load <= 1;
                    end
                    7'd45: begin
                        if (seen_store0 || writes < 1 ||
                            (!STANDALONE_STORE && !seen_load))
                            $fatal(1, "Unexpected/duplicate first Store completion");
                        seen_store0 <= 1;
                    end
                    7'd46: begin
                        if (seen_store1 || !seen_store0 || writes != 2)
                            $fatal(1, "Unexpected/duplicate second Store completion");
                        seen_store1 <= 1;
                    end
                    default: $fatal(1, "Unexpected completion age=%0d", done_age);
                endcase
                completions <= completions + 1;
            end
        end
    end

    task automatic send_command(input logic is_store, input logic [6:0] rob_age,
                                input logic [31:0] address);
        @(negedge clk);
        mem_valid = 1;
        mem_store = is_store;
        age = rob_age;
        base = address;
        do @(posedge clk); while (!mem_ready);
        @(negedge clk);
        mem_valid = 0;
    endtask

    initial begin
        repeat (3) @(negedge clk);
        rst_n = 1;
        send_command(1, 7'd45, 32'h0001_0100);
        send_command(1, 7'd46, 32'h0001_0200);

        if (STANDALONE_STORE) begin
            dtcm_write_ready = 1;
            wait (done === 1'b1);
            repeat (4) begin
                @(negedge clk);
                if (!done || done_age !== 7'd45 || !busy || reads != 1 ||
                    matrix_rd_en || dtcm_write_valid)
                    $fatal(1, "Store completion/context changed while stalled");
            end
            done_ready = 1;
        end else begin
            wait (dtcm_write_valid);
            send_command(0, 7'd17, 32'h0001_0800);
            // Align the final DTCM write with the final matrix write.
            do @(negedge clk); while (!ab_wr_en);
            if (!dtcm_write_valid)
                $fatal(1, "Store not ready for completion collision");
            dtcm_write_ready = 1;
        end

        wait (completions == (STANDALONE_STORE ? 2 : 3));
        repeat (5) @(negedge clk);
        if (busy || done || reads != 2 || writes != 2 || !seen_store0 || !seen_store1 ||
            completions != (STANDALONE_STORE ? 2 : 3) ||
            (!STANDALONE_STORE && (!seen_load || collisions != 1)))
            $fatal(1, "Completion test did not drain cleanly");
        $display("PASS Matrix DMA completion standalone_store=%0d transpose=%0d completions=%0d collisions=%0d",
                 STANDALONE_STORE, TRANSPOSE, completions, collisions);
        $finish;
    end

    initial begin
        #5000;
        $fatal(1, "Completion test timeout reads=%0d writes=%0d completions=%0d",
               reads, writes, completions);
    end
endmodule

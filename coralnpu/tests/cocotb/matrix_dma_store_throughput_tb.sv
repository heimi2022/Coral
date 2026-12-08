`timescale 1ns/1ps

// Include the synchronous C read response and MatrixDma's format conversion.
module matrix_dma_store_throughput_tb #(
    parameter int STALL_MODE = 0
);
    logic clk = 0;
    always #5 clk = !clk;
    logic rst_n = 0;
    logic valid = 0;
    wire ready, busy, done;
    wire [6:0] done_age;
    wire read_en, read_nblock, read_half;
    wire [1:0] read_reg, read_source;
    wire [5:0] read_row;
    logic read_valid = 0;
    logic [511:0] read_data = '0;
    wire write_valid;
    wire [13:0] write_addr;
    wire [511:0] write_data;
    wire [63:0] write_mask;
    wire write_ready;
    integer cycle = 0, reads = 0, writes = 0;
    integer start_cycle = -1, first_write = -1, last_write = -1;
    integer held_cycles = 0;
    logic stalled = 0;
    logic [589:0] held_payload;

    // Exercise both periodic contention and a long pause after writes begin.
    assign write_ready = STALL_MODE == 0 ? 1'b1 :
        STALL_MODE == 1 ? (cycle % 5 != 1 && cycle % 7 != 2) :
        !(writes >= 8 && held_cycles < 40);

    MatrixDma dut (
        .clk(clk), .rst_n(rst_n),
        .mem_valid_i(valid), .mem_ready_o(ready), .mem_store_i(1'b1),
        .mem_rob_age_i(7'd35), .mem_reg_i(3'd4), .mem_ab_scale_sel_i(1'b0),
        .mem_elem_bytes_i(2'd2), .mem_base_i(32'h0001_0000),
        .mem_stride_i(32'd256), .mem_rows_i(8'd64), .mem_cols_i(8'd64),
        .matrix_rd_en_o(read_en), .matrix_rd_reg_o(read_reg),
        .matrix_rd_addr_o(read_row), .matrix_rd_nblock_o(read_nblock),
        .matrix_rd_half_o(read_half), .matrix_rd_source_sel_o(read_source),
        .matrix_rd_valid_i(read_valid), .matrix_rd_data_i(read_data),
        .busy_o(busy), .done_valid_o(done), .done_rob_age_o(done_age),
        .ab_wr_en_o(), .ab_wr_reg_o(), .ab_wr_row_o(),
        .ab_wr_data_o(), .ab_wr_dst_sel_o(),
        .dtcm_read_valid_o(), .dtcm_read_ready_i(1'b0), .dtcm_read_addr_o(),
        .dtcm_rvalid_i(1'b0), .dtcm_rdata_i(512'b0),
        .dtcm_write_valid_o(write_valid), .dtcm_write_ready_i(write_ready),
        .dtcm_write_addr_o(write_addr), .dtcm_write_data_o(write_data),
        .dtcm_write_mask_o(write_mask)
    );

    function automatic [511:0] pattern(input integer block_index, input bit ieee);
        logic [511:0] value;
        for (integer lane = 0; lane < 16; lane = lane + 1)
            value[lane*32 +: 32] = (ieee ? 32'h3f00_0000 : 32'h7e00_0000) |
                                   (block_index * 16 + lane);
        return value;
    endfunction

    always @(posedge clk) begin
        if (!rst_n) begin
            read_valid <= 1'b0;
        end else begin
            cycle <= cycle + 1;
            if (dut.u_matrix_dma_store.cmd_pop)
                start_cycle <= cycle;
            if (STALL_MODE == 2 && writes >= 8 && held_cycles < 40)
                held_cycles <= held_cycles + 1;

            read_valid <= read_en;
            if (read_en) begin
                if (reads >= 256 || read_reg != 0 || read_source != 2 ||
                    read_row != reads / 4 ||
                    {read_nblock, read_half} != reads % 4)
                    $fatal(1, "C read address/select mismatch block=%0d", reads);
                read_data <= pattern(reads, 1'b0);
                reads <= reads + 1;
            end
            if (dut.u_matrix_dma_store.read_reserved_q > 4)
                $fatal(1, "Store exceeded four outstanding blocks");
            if (read_valid && !dut.u_store_read_data_process.in_ready_o)
                $fatal(1, "Store could not accept a C register response");
            if (stalled && (!write_valid ||
                {write_addr, write_mask, write_data} !== held_payload))
                $fatal(1, "DTCM request changed under backpressure");
            stalled <= write_valid && !write_ready;
            if (write_valid && !write_ready)
                held_payload <= {write_addr, write_mask, write_data};

            if (write_valid && write_ready) begin
                if (writes >= 256 || write_addr !== writes[13:0] ||
                    write_mask !== {64{1'b1}} ||
                    write_data !== pattern(writes, 1'b1))
                    $fatal(1, "DTCM address/mask/data mismatch block=%0d", writes);
                if (STALL_MODE == 0 && last_write >= 0 && cycle != last_write + 1)
                    $fatal(1, "Bubble in continuous Store: previous=%0d current=%0d",
                           last_write, cycle);
                if (first_write < 0)
                    first_write <= cycle;
                last_write <= cycle;
                writes <= writes + 1;
            end
            if (done) begin
                if (done_age !== 7'd35 || reads != 256 || writes != 256)
                    $fatal(1, "Invalid Store completion reads=%0d writes=%0d", reads, writes);
                if (STALL_MODE == 0 && last_write - first_write != 255)
                    $fatal(1, "Expected 256 consecutive DTCM writes");
                if (STALL_MODE == 2 && held_cycles != 40)
                    $fatal(1, "Long backpressure case was not exercised");
                $display("PASS Matrix DMA Store throughput stall_mode=%0d blocks=%0d start_to_last_write=%0d write_span=%0d",
                         STALL_MODE, writes, last_write - start_cycle,
                         last_write - first_write + 1);
                $finish;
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
        repeat (3000) @(negedge clk);
        $fatal(1, "Store timeout reads=%0d writes=%0d", reads, writes);
    end
endmodule

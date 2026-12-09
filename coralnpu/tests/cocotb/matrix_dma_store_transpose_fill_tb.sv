`timescale 1ns/1ps

// Full Store path: queued mode changes, conversion, ping-pong SRAM and DTCM handshakes.
module matrix_dma_store_transpose_fill_tb #(
    parameter int ROWS = 19,
    parameter int COLS = 17,
    parameter int STALL_MODE = 1
);
    localparam int STRIPES = (COLS + 15) / 16;
    localparam int ROW_BLOCKS = (ROWS + 15) / 16;
    localparam int SOURCE_BLOCKS = ROWS * STRIPES;
    localparam int OUTPUT_BLOCKS = COLS * ROW_BLOCKS;
    logic clk = 0;
    always #5 clk = !clk;
    logic rst_n = 0, valid = 0, transpose = 0;
    logic [6:0] age = 7;
    logic [2:0] reg_index = 5;
    logic [7:0] rows = 1, cols = 16;
    logic [31:0] base = 32'h10000, stride = 256;
    wire ready, busy, done;
    wire [6:0] done_age;
    wire read_en, read_nblock, read_half;
    wire [1:0] read_reg, read_source;
    wire [5:0] read_row;
    logic read_valid = 0;
    logic [511:0] read_data = '0;
    wire write_valid, write_ready;
    wire [13:0] write_addr;
    wire [511:0] write_data;
    integer cycle = 0, phase = 0, completions = 0;
    integer reads = 0, fills = 0, drain_reads = 0, writes = 0;
    integer total_writes = 0, long_stall_cycles = 0;
    integer last_read_cycle = -1, last_write_cycle = -1;
    logic stalled = 0;
    logic [525:0] held_payload;
    logic saw_overlap = 0;
    logic [1:0] expected_busy = 0;
    integer block_index, source_row, source_col;

    assign write_ready = cycle >= 40 && (STALL_MODE == 0 ? 1'b1 :
        STALL_MODE == 1 ? (cycle % 5 != 1 && cycle % 7 != 2) :
        !(phase == 1 && writes >= OUTPUT_BLOCKS / 2 && long_stall_cycles < 40));

    MatrixDma dut (
        .clk(clk), .rst_n(rst_n),
        .mem_valid_i(valid), .mem_ready_o(ready), .mem_store_i(1'b1),
        .mem_transpose_i(transpose), .mem_rob_age_i(age), .mem_reg_i(reg_index),
        .mem_ab_scale_sel_i(1'b0), .mem_elem_bytes_i(2'd2),
        .mem_base_i(base), .mem_stride_i(stride), .mem_rows_i(rows), .mem_cols_i(cols),
        .matrix_rd_en_o(read_en), .matrix_rd_reg_o(read_reg),
        .matrix_rd_addr_o(read_row), .matrix_rd_nblock_o(read_nblock),
        .matrix_rd_half_o(read_half), .matrix_rd_source_sel_o(read_source),
        .matrix_rd_valid_i(read_valid), .matrix_rd_data_i(read_data),
        .busy_o(busy), .done_valid_o(done), .done_rob_age_o(done_age),
        .ab_wr_en_o(), .ab_wr_reg_o(), .ab_wr_row_o(), .ab_wr_data_o(), .ab_wr_dst_sel_o(),
        .dtcm_read_valid_o(), .dtcm_read_ready_i(1'b0), .dtcm_read_addr_o(),
        .dtcm_rvalid_i(1'b0), .dtcm_rdata_i(512'b0),
        .dtcm_write_valid_o(write_valid), .dtcm_write_ready_i(write_ready),
        .dtcm_write_addr_o(write_addr), .dtcm_write_data_o(write_data)
    );

    function automatic [31:0] element(input integer reg_id, input integer row,
                                      input integer col, input bit ieee);
        return (ieee ? 32'h3f00_0000 : 32'h7e00_0000) | (reg_id << 12) | (row * 64 + col);
    endfunction

    function automatic integer expected_reg(input integer command_id);
        case (command_id)
            0: return 1;
            1: return 2;
            2: return 3;
            default: return 0;
        endcase
    endfunction

    always @(posedge clk) begin
        if (!rst_n) begin
            read_valid <= 0;
        end else begin
            cycle = cycle + 1;
            read_valid <= read_en;
            if (dut.u_matrix_dma_store.stt_buffer_busy_q !== expected_busy)
                $fatal(1, "SRAM reservation released before final DTCM handshake");
            if (dut.u_matrix_dma_store.cmd_pop) expected_busy = 0;
            if (read_en) begin
                if (read_source != 2 || read_reg != expected_reg(phase))
                    $fatal(1, "Queued command context mismatch phase=%0d", phase);
                if (phase == 1 || phase == 3) begin
                    if (reads >= SOURCE_BLOCKS || read_row != reads % ROWS ||
                        {read_nblock, read_half} != reads / ROWS)
                        $fatal(1, "Transpose source order mismatch read=%0d", reads);
                    if (reads % ROWS == 0) begin
                        if (expected_busy[(reads / ROWS) % 2])
                            $fatal(1, "Refill of occupied SRAM group");
                        expected_busy[(reads / ROWS) % 2] = 1;
                    end else if (cycle != last_read_cycle + 1) begin
                        $fatal(1, "Bubble inside a reserved source stripe");
                    end
                    last_read_cycle = cycle;
                end else if (reads != 0 || read_row != 0 || read_nblock || read_half) begin
                    $fatal(1, "Invalid normal Store source read");
                end
                for (integer lane = 0; lane < 16; lane++)
                    read_data[lane*32 +: 32] <= element(read_reg, read_row,
                        16 * {read_nblock, read_half} + lane, 1'b0);
                reads = reads + 1;
            end
            if (read_valid && !dut.u_store_read_data_process.in_ready_o)
                $fatal(1, "Unavoidable C response was backpressured");
            if (dut.u_matrix_dma_store.stt_fill_fire) begin
                if (fills >= SOURCE_BLOCKS || dut.u_matrix_dma_store.stt_fill_row_q != fills % ROWS ||
                    dut.u_matrix_dma_store.stt_fill_buffer_q != (fills / ROWS) % 2)
                    $fatal(1, "Converted data fill coordinate mismatch fill=%0d", fills);
                fills = fills + 1;
            end
            if (dut.u_matrix_dma_store.stt_read_fire) begin
                if (drain_reads >= OUTPUT_BLOCKS ||
                    dut.u_matrix_dma_store.stt_drain_stripe_q != (drain_reads / ROW_BLOCKS) / 16 ||
                    dut.u_matrix_dma_store.stt_drain_column_q != (drain_reads / ROW_BLOCKS) % 16 ||
                    dut.u_matrix_dma_store.stt_drain_row_block_q != drain_reads % ROW_BLOCKS ||
                    fills < ((drain_reads / ROW_BLOCKS) / 16 + 1) * ROWS)
                    $fatal(1, "Transpose SRAM read order/readiness mismatch request=%0d", drain_reads);
                if (fills < SOURCE_BLOCKS) saw_overlap = 1;
                drain_reads = drain_reads + 1;
            end
            if (stalled && (!write_valid || {write_addr, write_data} !== held_payload))
                $fatal(1, "DTCM payload changed under backpressure");
            stalled = write_valid && !write_ready;
            held_payload = {write_addr, write_data};
            if (STALL_MODE == 2 && phase == 1 &&
                writes >= OUTPUT_BLOCKS / 2 && long_stall_cycles < 40)
                long_stall_cycles = long_stall_cycles + 1;
            if (write_valid && write_ready) begin
                if (phase == 1 || phase == 3) begin
                    if (writes >= OUTPUT_BLOCKS || write_addr !=
                        (phase == 1 ? 16 : 12000) + (writes / ROW_BLOCKS) *
                        (phase == 1 ? 8 : ROW_BLOCKS + 1) + writes % ROW_BLOCKS)
                        $fatal(1, "Transpose DTCM address mismatch phase=%0d write=%0d addr=%0d",
                               phase, writes, write_addr);
                    for (integer lane = 0; lane < 16; lane++) begin
                        source_row = (writes % ROW_BLOCKS)*16 + lane;
                        source_col = writes / ROW_BLOCKS;
                        if (source_row < ROWS && write_data[lane*32 +: 32] !==
                            element(expected_reg(phase), source_row, source_col, 1'b1))
                            $fatal(1, "Transpose DTCM data mismatch write=%0d lane=%0d", writes, lane);
                    end
                    if (dut.u_matrix_dma_store.stt_response_stripe_last_q) begin
                        block_index = (writes / ROW_BLOCKS) / 16;
                        expected_busy[block_index % 2] = 0;
                    end
                    // No bubbles within an output stripe when the consumer is always ready.
                    if (STALL_MODE == 0 && writes % (16 * ROW_BLOCKS) != 0 &&
                        cycle != last_write_cycle + 1)
                        $fatal(1, "Bubble inside continuous transpose output stripe");
                end else begin
                    if (writes != 0 || write_addr != (phase == 0 ? 0 : 2048))
                        $fatal(1, "Normal Store DTCM address mismatch");
                    for (integer lane = 0; lane < 16; lane++)
                        if (write_data[lane*32 +: 32] !== element(expected_reg(phase), 0, lane, 1'b1))
                            $fatal(1, "Normal Store DTCM data mismatch");
                end
                last_write_cycle = cycle;
                writes = writes + 1;
                total_writes = total_writes + 1;
            end
            if (done) begin
                if (done_age != (phase == 0 ? 7 : phase == 1 ? 43 : phase == 2 ? 55 : 60) ||
                    reads != ((phase == 1 || phase == 3) ? SOURCE_BLOCKS : 1) ||
                    writes != ((phase == 1 || phase == 3) ? OUTPUT_BLOCKS : 1) || expected_busy != 0)
                    $fatal(1, "Premature/incorrect completion phase=%0d reads=%0d writes=%0d", phase, reads, writes);
                if ((phase == 1 || phase == 3) && (fills != SOURCE_BLOCKS || drain_reads != OUTPUT_BLOCKS))
                    $fatal(1, "Incomplete transpose pipeline at completion");
                phase = phase + 1;
                completions = completions + 1;
                reads = 0; fills = 0; drain_reads = 0; writes = 0;
                last_read_cycle = -1; last_write_cycle = -1;
            end
            if (cycle > 4000) $fatal(1, "Store timeout phase=%0d", phase);
        end
    end

    task automatic send_command(input bit transposed, input integer rob_age,
                                input integer reg_id, input integer local_line,
                                input integer stride_lines);
        @(negedge clk);
        valid = 1; transpose = transposed; age = rob_age; reg_index = 4 + reg_id;
        rows = transposed ? ROWS : 1; cols = transposed ? COLS : 16;
        base = 32'h10000 + local_line * 64; stride = stride_lines * 64;
        do @(posedge clk); while (!ready);
        @(negedge clk); valid = 0;
    endtask

    initial begin
        repeat (3) @(negedge clk);
        rst_n = 1;
        send_command(0, 7, 1, 0, 4);
        send_command(1, 43, 2, 16, 8);
        send_command(0, 55, 3, 2048, 4);
        send_command(1, 60, 0, 12000, ROW_BLOCKS + 1);
        transpose = 0; age = 0; reg_index = 0; rows = 1; cols = 1; base = 0; stride = 0;
        wait (completions == 4);
        repeat (8) @(negedge clk);
        if (busy || done || write_valid || read_en || stalled ||
            total_writes != 2 * OUTPUT_BLOCKS + 2)
            $fatal(1, "Store failed to drain");
        if (ROWS > 2 && STRIPES > 1 && !saw_overlap)
            $fatal(1, "Did not exercise overlapping fill and drain");
        if (STALL_MODE == 2 && long_stall_cycles != 40)
            $fatal(1, "Long DTCM backpressure was not exercised");
        $display("PASS ST_C/ST_CT queued round trips rows=%0d cols=%0d stripes=%0d writes=%0d stall_mode=%0d",
                 ROWS, COLS, STRIPES, total_writes, STALL_MODE);
        $finish;
    end
endmodule

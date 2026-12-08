`timescale 1ns/1ps

module matrix_dma_store_transpose_map_tb #(
    parameter int ROWS = 64,
    parameter int COLS = 16
);
    reg clock = 1'b0;
    always #5 clock = !clock;
    reg rst_n = 1'b0;
    reg write_valid = 1'b0;
    reg write_buffer = 1'b0;
    reg [5:0] fill_row = '0;
    reg [511:0] write_data = '0;
    reg read_valid = 1'b0;
    wire read_ready, response_valid;
    reg read_buffer = 1'b0;
    reg [3:0] drain_column = '0;
    reg [1:0] drain_block = '0;
    reg response_ready = 1'b1;
    wire [511:0] response_data;

    transpose_buffer dut (
        .clock(clock), .rst_n(rst_n),
        .fifo_mode_i(1'b0),
        .fill_row_i(fill_row), .drain_column_i(drain_column),
        .drain_row_block_i(drain_block), .fifo_push_valid_i(1'b0), .fifo_push_ready_o(),
        .write_valid_i(write_valid), .write_buffer_i(write_buffer),
        .write_data_i(write_data),
        .read_valid_i(read_valid), .read_ready_o(read_ready),
        .read_buffer_i(read_buffer),
        .read_valid_o(response_valid), .read_response_ready_i(response_ready),
        .read_data_o(response_data)
    );

    function automatic [31:0] pattern(input integer group_id, input integer row, input integer col);
        pattern = 32'h3f000000 | (group_id << 16) | (row * 16 + col + 1);
    endfunction

    initial begin
        repeat (2) @(negedge clock);
        rst_n = 1'b1;
        for (integer group_id = 0; group_id < 2; group_id++) begin
            for (integer row = 0; row < ROWS; row++) begin
                @(negedge clock);
                write_valid = 1'b1;
                write_buffer = group_id;
                fill_row = row;
                for (integer col = 0; col < 16; col++)
                    write_data[col*32 +: 32] = pattern(group_id, row, col);
            end
            @(negedge clock);
            write_valid = 1'b0;
        end

        for (integer group_id = 0; group_id < 2; group_id++) begin
            for (integer col = 0; col < COLS; col++) begin
                for (integer block_idx = 0; block_idx < (ROWS + 15) / 16; block_idx++) begin
                    @(negedge clock);
                    read_valid = 1'b1;
                    read_buffer = group_id;
                    drain_column = col;
                    drain_block = block_idx;
                    @(posedge clock);
                    if (!read_ready)
                        $fatal(1, "Unexpected read stall");
                    #2;
                    if (!response_valid)
                        $fatal(1, "Missing synchronous read response");
                    for (integer lane = 0; lane < 16; lane++)
                        if (block_idx*16 + lane < ROWS &&
                            response_data[lane*32 +: 32] !== pattern(group_id, block_idx*16 + lane, col))
                            $fatal(1, "Transpose mismatch group=%0d column=%0d block=%0d lane=%0d",
                                   group_id, col, block_idx, lane);

                    // Changing next-request coordinates must not reorder a stalled response.
                    @(negedge clock);
                    read_valid = 1'b0;
                    response_ready = 1'b0;
                    drain_column = col + 1;
                    repeat (2) begin
                        @(posedge clock);
                        #2;
                        if (!response_valid || read_ready)
                            $fatal(1, "Response backpressure not retained");
                        for (integer lane = 0; lane < 16; lane++)
                            if (block_idx*16 + lane < ROWS &&
                                response_data[lane*32 +: 32] !== pattern(group_id, block_idx*16 + lane, col))
                                $fatal(1, "Stalled response changed with request coordinates");
                    end
                    @(negedge clock);
                    response_ready = 1'b1;
                end
            end
        end
        @(posedge clock);
        #2;
        if (response_valid)
            $fatal(1, "Response failed to drain");
        $display("PASS integrated transpose SRAM: rows=%0d cols=%0d both groups and response backpressure",
                 ROWS, COLS);
        $finish;
    end
endmodule

`timescale 1ns/1ps

module matrix_dma_dtcm_load_tb;
    parameter logic [19:0] DTCM_BASE = 20'h10000;

    logic clk = 0;
    always #5 clk = ~clk;
    logic rst_n = 0;

    logic mem_valid_i = 0;
    wire mem_ready_o, busy_o, done_valid_o;
    logic [6:0] mem_rob_age_i = 0;
    logic [1:0] mem_reg_i = 0;
    logic mem_ab_scale_sel_i = 0;
    logic [1:0] mem_elem_bytes_i = 0;
    logic [19:0] mem_base_i = 0;
    logic [15:0] mem_stride_i = 0;
    logic [7:0] mem_rows_i = 0, mem_cols_i = 0;
    wire [6:0] done_rob_age_o;
    wire done_ready_i;
    integer completion_stall_cycles = 0;
    wire ab_wr_en_o, ab_wr_dst_sel_o;
    wire [1:0] ab_wr_reg_o;
    wire [5:0] ab_wr_row_o;
    wire [511:0] ab_wr_data_o;
    wire dtcm_read_valid_o;
    wire [11:0] dtcm_read_addr_o;
    wire dtcm_read_ready_i;
    logic dtcm_rvalid_i = 0;
    logic [511:0] dtcm_rdata_i = 0;
    integer cycle = 0;

    // Periodically stall DTCM to check that the request address remains stable.
    assign dtcm_read_ready_i = (cycle % 7 != 2) && (cycle % 7 != 3);

    MatrixDmaLoad #(
        .ROB_AGE_W(7), .REG_IDX(2), .CMD_QUEUE_DEPTH(3), .DTCM_BASE(DTCM_BASE)
    ) dut (
        .clk(clk), .rst_n(rst_n),
        .load_valid_i(mem_valid_i), .load_ready_o(mem_ready_o),
        .load_rob_age_i(mem_rob_age_i), .load_reg_i(mem_reg_i),
        .load_ab_scale_sel_i(mem_ab_scale_sel_i),
        .load_elem_bytes_i(mem_elem_bytes_i), .load_base_i(mem_base_i),
        .load_stride_i(mem_stride_i), .load_rows_i(mem_rows_i), .load_cols_i(mem_cols_i),
        .busy_o(busy_o), .done_valid_o(done_valid_o), .done_rob_age_o(done_rob_age_o),
        .done_ready_i(done_ready_i),
        .ab_wr_en_o(ab_wr_en_o), .ab_wr_reg_o(ab_wr_reg_o),
        .ab_wr_row_o(ab_wr_row_o), .ab_wr_data_o(ab_wr_data_o),
        .ab_wr_dst_sel_o(ab_wr_dst_sel_o),
        .dtcm_read_valid_o(dtcm_read_valid_o), .dtcm_read_ready_i(dtcm_read_ready_i),
        .dtcm_read_addr_o(dtcm_read_addr_o), .dtcm_rvalid_i(dtcm_rvalid_i),
        .dtcm_rdata_i(dtcm_rdata_i)
    );

    localparam integer COMMANDS = 3;
    integer local_base [0:COMMANDS-1];
    integer stride_bytes [0:COMMANDS-1];
    integer row_count [0:COMMANDS-1];
    integer row_bytes [0:COMMANDS-1];
    integer reg_index [0:COMMANDS-1];
    integer scale_sel [0:COMMANDS-1];
    integer rob_age [0:COMMANDS-1];
    integer request_command = 0, request_row = 0;
    integer write_command = 0, write_row = 0, done_count = 0;
    integer request_count = 0, write_count = 0;
    logic stalled_q = 0;
    logic [11:0] stalled_addr_q;

    // Hold the first completion while later commands are already queued.
    assign done_ready_i = done_count != 0 || completion_stall_cycles >= 4;

    function automatic [7:0] memory_byte(input integer byte_address);
        memory_byte = (byte_address * 13) ^ (byte_address >> 6) ^
                      (byte_address >> 12) ^ 8'h5b;
    endfunction

    function automatic [511:0] memory_line(input integer line_address);
        reg [511:0] value;
        begin
            for (integer lane = 0; lane < 64; lane = lane + 1)
                value[lane*8 +: 8] = memory_byte(line_address*64 + lane);
            memory_line = value;
        end
    endfunction

    // One-cycle synchronous DTCM read model, matching the real port contract.
    always @(posedge clk) begin
        if (!rst_n) begin
            dtcm_rvalid_i <= 1'b0;
            dtcm_rdata_i <= '0;
            cycle <= 0;
        end else begin
            cycle <= cycle + 1;
            dtcm_rvalid_i <= dtcm_read_valid_o && dtcm_read_ready_i;
            if (dtcm_read_valid_o && dtcm_read_ready_i)
                dtcm_rdata_i <= memory_line(dtcm_read_addr_o);
        end
    end

    always @(posedge clk) begin : monitor
        integer expected_line;
        reg [511:0] expected_data;
        if (rst_n) begin
            if (stalled_q && (!dtcm_read_valid_o || dtcm_read_addr_o !== stalled_addr_q))
                $fatal(1, "DTCM request changed while stalled");
            stalled_q <= dtcm_read_valid_o && !dtcm_read_ready_i;
            stalled_addr_q <= dtcm_read_addr_o;

            if (dtcm_read_valid_o && dtcm_read_ready_i) begin
                if (request_command >= COMMANDS || request_row >= row_count[request_command])
                    $fatal(1, "Unexpected extra DTCM read");
                expected_line = (local_base[request_command] +
                                 request_row*stride_bytes[request_command]) / 64;
                if (dtcm_read_addr_o !== expected_line[11:0])
                    $fatal(1, "Read address mismatch cmd=%0d row=%0d got=%h expected=%h",
                           request_command, request_row, dtcm_read_addr_o, expected_line);
                request_count <= request_count + 1;
                if (request_row + 1 == row_count[request_command]) begin
                    request_command <= request_command + 1;
                    request_row <= 0;
                end else begin
                    request_row <= request_row + 1;
                end
            end

            if (ab_wr_en_o) begin
                if (write_command >= COMMANDS || write_row >= row_count[write_command])
                    $fatal(1, "Unexpected extra matrix write");
                expected_line = (local_base[write_command] +
                                 write_row*stride_bytes[write_command]) / 64;
                expected_data = memory_line(expected_line);
                if (ab_wr_reg_o !== reg_index[write_command][1:0] ||
                    ab_wr_dst_sel_o !== scale_sel[write_command][0] ||
                    ab_wr_row_o !== write_row[5:0] || ab_wr_data_o !== expected_data)
                    $fatal(1, "Write mismatch cmd=%0d row=%0d", write_command, write_row);
                write_count <= write_count + 1;
                if (write_row + 1 == row_count[write_command]) begin
                    write_command <= write_command + 1;
                    write_row <= 0;
                end else begin
                    write_row <= write_row + 1;
                end
            end

            if (done_valid_o && !done_ready_i) begin
                if (done_rob_age_o !== rob_age[0][6:0] || !busy_o ||
                    dtcm_read_valid_o || ab_wr_en_o || request_count != row_count[0])
                    $fatal(1, "Load did not hold completion and queued commands under backpressure");
                completion_stall_cycles <= completion_stall_cycles + 1;
            end

            if (done_valid_o && done_ready_i) begin
                if (done_count >= COMMANDS || done_rob_age_o !== rob_age[done_count][6:0])
                    $fatal(1, "Completion age/order mismatch index=%0d age=%0d",
                           done_count, done_rob_age_o);
                done_count <= done_count + 1;
            end
        end else begin
            stalled_q <= 1'b0;
        end
    end

    task automatic send_command(input integer index);
        begin
            @(negedge clk);
            mem_valid_i = 1'b1;
            mem_rob_age_i = rob_age[index];
            mem_reg_i = reg_index[index];
            mem_ab_scale_sel_i = scale_sel[index];
            mem_elem_bytes_i = (index == 1) ? 1 : 0;
            mem_base_i = DTCM_BASE + local_base[index];
            mem_stride_i = stride_bytes[index];
            mem_rows_i = row_count[index];
            mem_cols_i = (index == 1) ? row_bytes[index]/2 : row_bytes[index];
            do @(posedge clk); while (!mem_ready_o);
            if (index == 0 && busy_o !== 1'b0)
                $fatal(1, "First load asserted busy before the FIFO captured it");
            @(negedge clk);
            if (busy_o !== 1'b1)
                $fatal(1, "Accepted load missing from busy state");
            mem_valid_i = 1'b0;
        end
    endtask

    initial begin
        local_base[0] = 'h0000; stride_bytes[0] = 64; row_count[0] = 3;
        row_bytes[0] = 64; reg_index[0] = 0; scale_sel[0] = 0; rob_age[0] = 17;
        local_base[1] = 'h1000; stride_bytes[1] = 128; row_count[1] = 2;
        row_bytes[1] = 32; reg_index[1] = 1; scale_sel[1] = 0; rob_age[1] = 43;
        local_base[2] = 'h2000; stride_bytes[2] = 64; row_count[2] = 4;
        row_bytes[2] = 16; reg_index[2] = 2; scale_sel[2] = 1; rob_age[2] = 91;

        repeat (4) @(negedge clk);
        rst_n = 1'b1;
        for (integer cmd = 0; cmd < COMMANDS; cmd = cmd + 1)
            send_command(cmd);

        for (integer timeout = 0; timeout < 500; timeout = timeout + 1) begin
            @(negedge clk);
            if (done_count == COMMANDS) begin
                repeat (3) @(negedge clk);
                if (busy_o || request_count != 9 || write_count != 9 ||
                    request_command != COMMANDS || write_command != COMMANDS ||
                    completion_stall_cycles != 4)
                    $fatal(1, "Load did not drain cleanly");
                $display("PASS MatrixDmaLoad aligned A/B and scale regression base=%h",
                         DTCM_BASE);
                $finish;
            end
        end
        $fatal(1, "Load regression timeout done=%0d reads=%0d writes=%0d busy=%b",
               done_count, request_count, write_count, busy_o);
    end
endmodule

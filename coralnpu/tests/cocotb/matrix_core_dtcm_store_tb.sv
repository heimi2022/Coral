`timescale 1ns/1ps

module matrix_core_dtcm_store_tb;
    parameter logic [19:0] DTCM_BASE = 20'h10000;
    logic clk = 0, rst_n = 0;
    always #10 clk = ~clk;
    logic mem_valid = 0;
    wire mem_ready, busy, done, done_mem;
    wire [6:0] done_age;
    wire read_valid, read_ready, rvalid;
    wire [11:0] read_addr;
    wire [511:0] rdata;
    wire write_valid, write_ready;
    wire [11:0] write_addr;
    wire [511:0] write_data;
    wire [63:0] write_mask;
    logic [3:0] p0_banks = 0;
    logic p0_write = 0;
    logic [11:0] p0_addr = 0;
    logic [511:0] p0_data = '0;
    wire p0_ready, p0_rvalid;
    wire [511:0] p0_rdata;

    logic init_wr = 0, init_commit = 0;
    logic [5:0] init_row = 0;
    logic init_nblock = 0;
    logic [1023:0] init_data = '0;
    integer reads = 0, writes = 0, completions = 0, stalls = 0;
    logic stalled = 0;
    logic [587:0] stalled_payload;

    MatrixCore #(.DTCM_BASE(DTCM_BASE)) dut (
        .clk(clk), .rst_n(rst_n),
        .matmul_valid_i(1'b0), .matmul_rob_age_i(7'b0), .matmul_op_i(2'b0),
        .matmul_ms1_i(3'b0), .matmul_ms2_i(3'b0), .matmul_md_i(3'b0),
        .zero_valid_i(1'b0), .zero_rob_age_i(7'b0), .zero_md_i(3'b0), .zero_reg_count_i(3'b0),
        .mem_valid_i(mem_valid), .mem_ready_o(mem_ready), .mem_rob_age_i(7'd45),
        .mem_op_i(4'd5), .mem_reg_i(3'd6), .mem_elem_width_i(2'd2),
        .mem_base_i({12'b0, DTCM_BASE} + 32'h100), .mem_stride_i(32'd256),
        .mem_rows_i(8'd2), .mem_cols_i(8'd35),
        .cfg_m_i(32'b0), .cfg_k_i(32'b0), .cfg_n_i(32'b0), .cfg_xmsaten_i(1'b0),
        .busy_o(busy), .done_valid_o(done), .done_is_mem_o(done_mem), .done_rob_age_o(done_age),
        .dtcm_read_valid_o(read_valid), .dtcm_read_ready_i(read_ready),
        .dtcm_read_addr_o(read_addr), .dtcm_rvalid_i(rvalid), .dtcm_rdata_i(rdata),
        .dtcm_write_valid_o(write_valid), .dtcm_write_ready_i(write_ready),
        .dtcm_write_addr_o(write_addr), .dtcm_write_data_o(write_data),
        .dtcm_write_mask_o(write_mask)
    );

    DTCM_256KB dtcm (
        .clock(clk), .reset(!rst_n),
        .bank_enable0(p0_banks), .write0(p0_write), .addr0(p0_addr),
        .wdata0(p0_data), .wmask0(64'hffff_ffff_ffff_ffff), .ready0(p0_ready),
        .rvalid0(p0_rvalid), .rdata0(p0_rdata),
        .valid1(read_valid), .addr1(read_addr), .ready1(read_ready),
        .rvalid1(rvalid), .rdata1(rdata),
        .valid2(write_valid), .addr2(write_addr), .wdata2(write_data),
        .wmask2(write_mask), .ready2(write_ready)
    );

    function automatic [31:0] expected_word(input integer row, input integer col);
        expected_word = 32'h3f00_0000 | (row * 64 + col);
    endfunction

    task automatic preload_line(input integer line);
        @(negedge clk);
        p0_banks = 4'hf; p0_write = 1; p0_addr = line; p0_data = {64{8'ha5}};
        @(posedge clk);
        if (!p0_ready) $fatal(1, "DTCM preload not accepted");
        @(negedge clk); p0_banks = 0;
    endtask

    task automatic init_c_row(input integer row, input integer nblock);
        @(negedge clk);
        init_row = row; init_nblock = nblock; init_wr = 1;
        for (integer col = 0; col < 32; col++)
            init_data[col*32 +: 32] = 32'h7e00_0000 | (row * 64 + nblock * 32 + col);
        @(negedge clk); init_wr = 0;
    endtask

    task automatic check_line(input integer line, input integer row, input integer beat);
        logic [511:0] expected;
        expected = {64{8'ha5}};
        for (integer col = 0; col < 16; col++)
            if (beat * 16 + col < 35)
                expected[col*32 +: 32] = expected_word(row, beat * 16 + col);
        @(negedge clk);
        p0_banks = 4'hf; p0_write = 0; p0_addr = line;
        @(posedge clk);
        if (!p0_ready) $fatal(1, "DTCM readback not accepted");
        #3;
        if (!p0_rvalid || p0_rdata !== expected)
            $fatal(1, "DTCM readback mismatch line=%0d got=%h expected=%h", line, p0_rdata, expected);
        @(negedge clk); p0_banks = 0;
    endtask

    always @(posedge clk) if (rst_n) begin
        if (read_valid) $fatal(1, "Store unexpectedly requested DTCM read port 1");
        if (dut.dma_c_rd_en_w) begin
            if (reads >= 6 || dut.dma_c_rd_reg_w !== 2 ||
                dut.dma_c_rd_addr_w !== (reads / 3) ||
                dut.dma_c_rd_nblock_w !== ((reads % 3) / 2) ||
                dut.dma_c_rd_half_w !== ((reads % 3) % 2))
                $fatal(1, "C register request mismatch reads=%0d", reads);
            reads = reads + 1;
        end
        if (stalled && (!write_valid || {write_addr, write_mask, write_data} !== stalled_payload))
            $fatal(1, "DTCM Store payload changed under backpressure");
        stalled = write_valid && !write_ready;
        stalled_payload = {write_addr, write_mask, write_data};
        if (stalled) stalls = stalls + 1;
        if (write_valid && write_ready) begin
            if (writes >= 6 || write_addr !== (4 + (writes / 3) * 4 + (writes % 3)) ||
                write_mask !== ((writes % 3 == 2) ? 64'hfff : 64'hffff_ffff_ffff_ffff))
                $fatal(1, "DTCM write address/mask mismatch writes=%0d addr=%0d mask=%h", writes, write_addr, write_mask);
            for (integer col = 0; col < 16; col++)
                if (write_data[col*32 +: 32] !== expected_word(writes / 3, (writes % 3) * 16 + col))
                    $fatal(1, "Converted Store data mismatch write=%0d col=%0d", writes, col);
            writes = writes + 1;
        end
        if (done) begin
            if (!done_mem || done_age !== 7'd45 || writes != 6 || reads != 6 || completions != 0)
                $fatal(1, "Invalid Store completion age=%0d reads=%0d writes=%0d", done_age, reads, writes);
            completions = completions + 1;
        end
    end

    initial begin
        // Initialize through the real C SRAM compute write and commit ports.
        force dut.pe_rd_write_valid_w = init_wr;
        force dut.pe_rd_write_reg_w = 3'd6;
        force dut.pe_rd_write_addr_w = init_row;
        force dut.pe_rd_write_nblock_w = init_nblock;
        force dut.pe_result_data_w = init_data;
        force dut.pe_c_zero_release_valid_w = init_commit;
        force dut.pe_c_zero_release_mask_w = 4'b0100;
        repeat (4) @(negedge clk);
        rst_n = 1;
        for (integer line = 4; line < 12; line++) preload_line(line);
        for (integer row = 0; row < 2; row++)
            for (integer block = 0; block < 2; block++) init_c_row(row, block);
        @(negedge clk); init_commit = 1;
        @(negedge clk); init_commit = 0;

        // Continuously contend for the same 64 KiB unit without touching Store data.
        p0_banks = 1; p0_write = 0; p0_addr = 15;
        mem_valid = 1;
        do @(posedge clk); while (!mem_ready);
        @(negedge clk); mem_valid = 0;
        wait (completions == 1);
        @(negedge clk); p0_banks = 0;
        for (integer row = 0; row < 2; row++)
            for (integer beat = 0; beat < 4; beat++)
                check_line(4 + row * 4 + beat, row, beat);
        repeat (3) @(negedge clk);
        if (busy || done || stalls == 0 || completions != 1)
            $fatal(1, "Missing Store completion or arbitration coverage");
        $display("PASS MatrixCore real C to DTCM base=%h reads=%0d writes=%0d stalls=%0d", DTCM_BASE, reads, writes, stalls);
        $finish;
    end

    initial begin
        #100000;
        $fatal(1, "Store integration timeout reads=%0d writes=%0d completions=%0d", reads, writes, completions);
    end
endmodule

`timescale 1ns/1ps

module matrix_core_dtcm_store_tb #(
    parameter logic [20:0] DTCM_BASE = 21'h10000,
    parameter bit TRANSPOSE = 0,
    parameter int ROWS = 2,
    parameter int COLS = 35,
    parameter int BASE_LINE = 4
);
    localparam int SOURCE_BLOCKS = (COLS + 15) / 16;
    localparam int OUTPUT_ROWS = TRANSPOSE ? COLS : ROWS;
    localparam int OUTPUT_BLOCKS = TRANSPOSE ? (ROWS + 15) / 16 : SOURCE_BLOCKS;
    localparam int STRIDE_LINES = OUTPUT_BLOCKS + 1;
    logic clk = 0, rst_n = 0;
    always #10 clk = ~clk;
    logic mem_valid = 0;
    wire mem_ready, busy, done, done_mem;
    wire [6:0] done_age;
    wire read_valid, read_ready, rvalid;
    wire [13:0] read_addr;
    wire [511:0] rdata;
    wire write_valid, write_ready;
    wire [13:0] write_addr;
    wire [511:0] write_data;
    logic [3:0] p0_banks = 0;
    logic p0_write = 0;
    logic [14:0] p0_addr = 0;
    logic [511:0] p0_data = '0;
    wire p0_ready, p0_rvalid;
    wire [511:0] p0_rdata;

    logic init_wr = 0, init_commit = 0;
    logic [5:0] init_row = 0;
    logic init_nblock = 0;
    logic [1023:0] init_data = '0;
    integer reads = 0, writes = 0, completions = 0, stalls = 0;
    logic stalled = 0;
    logic [525:0] stalled_payload;

    MatrixCore #(.DTCM_BASE(DTCM_BASE)) dut (
        .clk(clk), .rst_n(rst_n),
        .matmul_valid_i(1'b0), .matmul_rob_age_i(7'b0), .matmul_op_i(2'b0),
        .matmul_ms1_i(3'b0), .matmul_ms2_i(3'b0), .matmul_md_i(3'b0),
        .zero_valid_i(1'b0), .zero_rob_age_i(7'b0), .zero_md_i(3'b0), .zero_reg_count_i(3'b0),
        .mem_valid_i(mem_valid), .mem_ready_o(mem_ready), .mem_rob_age_i(7'd45),
        .mem_op_i(TRANSPOSE ? 4'd13 : 4'd5), .mem_reg_i(3'd6), .mem_elem_width_i(2'd2),
        .mem_base_i({11'b0, DTCM_BASE} + BASE_LINE * 64), .mem_stride_i(STRIDE_LINES * 64),
        .mem_rows_i(8'(ROWS)), .mem_cols_i(8'(COLS)),
        .cfg_m_i(32'b0), .cfg_k_i(32'b0), .cfg_n_i(32'b0),
        .busy_o(busy), .done_valid_o(done), .done_is_mem_o(done_mem), .done_rob_age_o(done_age),
        .dtcm_read_valid_o(read_valid), .dtcm_read_ready_i(read_ready),
        .dtcm_read_addr_o(read_addr), .dtcm_rvalid_i(rvalid), .dtcm_rdata_i(rdata),
        .dtcm_write_valid_o(write_valid), .dtcm_write_ready_i(write_ready),
        .dtcm_write_addr_o(write_addr), .dtcm_write_data_o(write_data)
    );

    DTCM_1MB dtcm (
        .clock(clk), .reset(!rst_n),
        .bank_enable0(p0_banks), .write0(p0_write), .addr0(p0_addr),
        .wdata0(p0_data), .wmask0(64'hffff_ffff_ffff_ffff), .ready0(p0_ready),
        .rvalid0(p0_rvalid), .rdata0(p0_rdata),
        .valid1(read_valid), .addr1(read_addr), .ready1(read_ready),
        .rvalid1(rvalid), .rdata1(rdata),
        .valid2(write_valid), .addr2(write_addr), .wdata2(write_data),
        .ready2(write_ready),
        .valid3(1'b0), .write3(1'b0), .addr3(15'b0), .wdata3(512'b0),
        .ready3(), .rvalid3(), .rdata3()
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
        // The tail block overwrites padding; the following unissued block stays intact.
        if (beat < OUTPUT_BLOCKS)
            for (integer col = 0; col < 16; col++)
                expected[col*32 +: 32] = TRANSPOSE ?
                    expected_word(beat * 16 + col, row) : expected_word(row, beat * 16 + col);
        @(negedge clk);
        p0_banks = 4'hf; p0_write = 0; p0_addr = line;
        @(posedge clk);
        if (!p0_ready) $fatal(1, "DTCM readback not accepted");
        #3;
        if (!p0_rvalid) $fatal(1, "Missing DTCM readback line=%0d", line);
        for (integer lane = 0; lane < 16; lane++)
            // Padding in the final transposed block is allowed to contain unwritten SRAM rows.
            if ((!TRANSPOSE || beat >= OUTPUT_BLOCKS || beat*16 + lane < ROWS) &&
                p0_rdata[lane*32 +: 32] !== expected[lane*32 +: 32])
                $fatal(1, "DTCM readback mismatch line=%0d lane=%0d", line, lane);
        @(negedge clk); p0_banks = 0;
    endtask

    always @(posedge clk) if (rst_n) begin
        if (read_valid) $fatal(1, "Store unexpectedly requested DTCM read port 1");
        if (dut.dma_c_rd_en_w) begin
            if (reads >= ROWS * SOURCE_BLOCKS || dut.dma_c_rd_reg_w !== 2 ||
                dut.dma_c_rd_addr_w !== (TRANSPOSE ? reads % ROWS : reads / SOURCE_BLOCKS) ||
                dut.dma_c_rd_nblock_w !== ((TRANSPOSE ? reads / ROWS : reads % SOURCE_BLOCKS) / 2) ||
                dut.dma_c_rd_half_w !== ((TRANSPOSE ? reads / ROWS : reads % SOURCE_BLOCKS) % 2))
                $fatal(1, "C register request mismatch reads=%0d", reads);
            reads = reads + 1;
        end
        if (stalled && (!write_valid || {write_addr, write_data} !== stalled_payload))
            $fatal(1, "DTCM Store payload changed under backpressure");
        stalled = write_valid && !write_ready;
        stalled_payload = {write_addr, write_data};
        if (stalled) stalls = stalls + 1;
        if (write_valid && write_ready) begin
            if (writes >= OUTPUT_ROWS * OUTPUT_BLOCKS || write_addr !==
                (BASE_LINE + (writes / OUTPUT_BLOCKS) * STRIDE_LINES + writes % OUTPUT_BLOCKS))
                $fatal(1, "DTCM write address mismatch writes=%0d addr=%0d", writes, write_addr);
            for (integer col = 0; col < 16; col++)
                if ((!TRANSPOSE || (writes % OUTPUT_BLOCKS) * 16 + col < ROWS) &&
                    write_data[col*32 +: 32] !== (TRANSPOSE ?
                        expected_word((writes % OUTPUT_BLOCKS) * 16 + col, writes / OUTPUT_BLOCKS) :
                        expected_word(writes / OUTPUT_BLOCKS, (writes % OUTPUT_BLOCKS) * 16 + col)))
                    $fatal(1, "Converted Store data mismatch write=%0d col=%0d", writes, col);
            writes = writes + 1;
        end
        if (done) begin
            if (!done_mem || done_age !== 7'd45 || writes != OUTPUT_ROWS * OUTPUT_BLOCKS ||
                reads != ROWS * SOURCE_BLOCKS || completions != 0)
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
        for (integer line = BASE_LINE; line < BASE_LINE + OUTPUT_ROWS * STRIDE_LINES; line++)
            preload_line(line);
        for (integer row = 0; row < ROWS; row++)
            for (integer block = 0; block < 2; block++) init_c_row(row, block);
        @(negedge clk); init_commit = 1;
        @(negedge clk); init_commit = 0;

        // Contend for the first target unit without touching the output allocation.
        p0_banks = 1; p0_write = 0; p0_addr = BASE_LINE & ~4095;
        if (p0_addr == BASE_LINE) p0_addr = BASE_LINE + 4095;
        mem_valid = 1;
        do @(posedge clk); while (!mem_ready);
        @(negedge clk); mem_valid = 0;
        wait (completions == 1);
        @(negedge clk); p0_banks = 0;
        for (integer row = 0; row < OUTPUT_ROWS; row++)
            for (integer beat = 0; beat < STRIDE_LINES; beat++)
                check_line(BASE_LINE + row * STRIDE_LINES + beat, row, beat);
        repeat (3) @(negedge clk);
        if (busy || done || stalls == 0 || completions != 1)
            $fatal(1, "Missing Store completion or arbitration coverage");
        $display("PASS MatrixCore real C to DTCM transpose=%0d rows=%0d cols=%0d base=%h line=%0d reads=%0d writes=%0d stalls=%0d",
                 TRANSPOSE, ROWS, COLS, DTCM_BASE, BASE_LINE, reads, writes, stalls);
        $finish;
    end

    initial begin
        #500000;
        $fatal(1, "Store integration timeout reads=%0d writes=%0d completions=%0d", reads, writes, completions);
    end
endmodule

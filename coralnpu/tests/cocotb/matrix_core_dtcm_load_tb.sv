`timescale 1ns/1ps

module matrix_core_dtcm_load_tb;
    parameter logic [19:0] DTCM_BASE = 20'h10000;
    localparam logic [3:0] MEM_LD_A = 0, MEM_LD_B = 1,
        MEM_LD_AT = 8, MEM_LD_BT = 9;
    logic clk = 0, rst_n = 0;
    always #10 clk = ~clk;
    logic mem_valid = 0;
    wire mem_ready, busy, done, done_mem, illegal;
    logic [6:0] age = 0;
    wire [6:0] done_age;
    logic [3:0] op = MEM_LD_A;
    logic [2:0] dest = 0;
    logic [1:0] width = 0;
    logic [31:0] base = 0, stride = 0;
    logic [7:0] rows = 0, cols = 0;
    wire read_valid, read_ready, rvalid, dtcm_write;
    wire [11:0] read_addr;
    wire [511:0] rdata;
    logic [3:0] p0_banks = 0;
    logic p0_write = 0;
    logic [11:0] p0_addr = 0;
    logic [511:0] p0_data = 0;
    logic [63:0] p0_mask = 0;
    wire p0_ready;
    wire arvalid, rready, awvalid, wvalid, wlast, bready;
    wire [31:0] awaddr;
    wire [7:0] awlen;
    wire [2:0] awsize;
    wire [1:0] awburst;
    wire [511:0] wdata;
    wire [63:0] wstrb;
    logic bvalid = 0;
    integer traffic_mode = 0;
    logic [1:0] traffic_unit = 0;
    wire [3:0] banks0 = traffic_mode != 0 ? 4'b0001 : p0_banks;
    wire [11:0] addr0 = traffic_mode != 0 ? {traffic_unit, 10'd15} : p0_addr;

    MatrixCore #(.DTCM_BASE(DTCM_BASE)) dut (
        .clk(clk), .rst_n(rst_n),
        .matmul_valid_i(1'b0), .matmul_rob_age_i(7'b0), .matmul_op_i(2'b0),
        .matmul_ms1_i(3'b0), .matmul_ms2_i(3'b0), .matmul_md_i(3'b0),
        .zero_valid_i(1'b0), .zero_rob_age_i(7'b0), .zero_md_i(3'b0),
        .zero_reg_count_i(3'b0),
        .mem_valid_i(mem_valid), .mem_ready_o(mem_ready), .mem_rob_age_i(age),
        .mem_op_i(op), .mem_reg_i(dest), .mem_elem_width_i(width),
        .mem_base_i(base), .mem_stride_i(stride), .mem_rows_i(rows), .mem_cols_i(cols),
        .cfg_m_i(32'b0), .cfg_k_i(32'b0), .cfg_n_i(32'b0), .cfg_xmsaten_i(1'b0),
        .busy_o(busy), .done_valid_o(done), .done_is_mem_o(done_mem),
        .done_illegal_o(illegal), .done_rob_age_o(done_age),
        .dtcm_read_valid_o(read_valid), .dtcm_read_ready_i(read_ready),
        .dtcm_read_addr_o(read_addr), .dtcm_rvalid_i(rvalid), .dtcm_rdata_i(rdata),
        .dtcm_write_valid_o(dtcm_write), .dtcm_write_ready_i(1'b0),
        .m_axi_arvalid_o(arvalid), .m_axi_arready_i(1'b1),
        .m_axi_rvalid_i(1'b1), .m_axi_rready_o(rready), .m_axi_rid_i(1'b0),
        .m_axi_rdata_i({512{1'b1}}), .m_axi_rresp_i(2'b10), .m_axi_rlast_i(1'b1),
        .m_axi_awvalid_o(awvalid), .m_axi_awready_i(1'b1),
        .m_axi_awaddr_o(awaddr), .m_axi_awlen_o(awlen),
        .m_axi_awsize_o(awsize), .m_axi_awburst_o(awburst),
        .m_axi_wvalid_o(wvalid), .m_axi_wready_i(1'b1),
        .m_axi_wdata_o(wdata), .m_axi_wstrb_o(wstrb), .m_axi_wlast_o(wlast),
        .m_axi_bvalid_i(bvalid), .m_axi_bready_o(bready),
        .m_axi_bid_i(1'b0), .m_axi_bresp_i(2'b0)
    );

    DTCM_256KB dtcm (
        .clock(clk), .reset(!rst_n),
        .bank_enable0(banks0), .write0(traffic_mode == 0 && p0_write), .addr0(addr0),
        .wdata0(p0_data), .wmask0(p0_mask), .ready0(p0_ready),
        .rvalid0(), .rdata0(),
        .valid1(read_valid), .addr1(read_addr), .ready1(read_ready),
        .rvalid1(rvalid), .rdata1(rdata),
        .valid2(1'b0), .addr2(12'b0), .wdata2(512'b0), .wmask2(64'b0), .ready2()
    );

    function automatic [7:0] pattern(input integer byte_addr);
        pattern = (byte_addr * 37) ^ (byte_addr >> 6) ^
                  (byte_addr >> 13) ^ (byte_addr >> 16) ^ 8'ha7;
    endfunction

    task automatic preload(input integer line);
        @(negedge clk);
        p0_banks = 15;
        p0_write = 1;
        p0_addr = line;
        p0_mask = '1;
        for (integer b = 0; b < 64; b++)
            p0_data[b*8 +: 8] = pattern(line*64+b);
        @(posedge clk);
        if (!p0_ready) $fatal(1, "Preload not accepted");
        @(negedge clk);
        p0_banks = 0;
    endtask

    integer writes = 0, completions = 0, reads = 0, sram_reads = 0;
    integer total_writes = 0, total_reads = 0;
    integer stalls = 0, same_grants = 0, different_grants = 0;
    integer expected_lines [0:1023];
    integer line_count = 0, local_base = 0, row_bytes = 0, effective_stride = 0;
    integer command_rows = 0, command_writes = 0;
    logic command_active = 0, command_done = 0;
    logic scale_command = 0;
    logic stalled = 0;
    logic [11:0] stalled_addr;
    logic [511:0] expected;

    function automatic [511:0] expected_chunk(input integer row, input integer chunk);
        expected_chunk = '0;
        for (integer b = 0; b < 64; b++)
            expected_chunk[b*8 +: 8] =
                pattern(local_base+row*effective_stride+chunk*64+b);
    endfunction

    always @(posedge clk) if (rst_n) begin
        if (arvalid !== 0 || rready !== 0 || dtcm_write !== 0 || awvalid !== 0 || wvalid !== 0)
            $fatal(1, "LOAD leaked to AXI/DTCM write");
        if (illegal || dut.dma_done_fault_w) $fatal(1, "False fault");
        if (stalled && (read_valid !== 1 || read_addr !== stalled_addr))
            $fatal(1, "DTCM request changed while stalled");
        stalled = read_valid && !read_ready;
        stalled_addr = read_addr;
        if (read_valid && |banks0) begin
            if (addr0[11:10] == read_addr[11:10]) begin
                if (p0_ready && read_ready) $fatal(1, "Same-unit double grant");
                if (!read_ready) stalls = stalls + 1;
                if (read_ready) same_grants = same_grants + 1;
            end else begin
                if (!p0_ready || !read_ready) $fatal(1, "Different units failed to run in parallel");
                different_grants = different_grants + 1;
            end
        end
        if (read_valid && read_ready) begin
            if (!command_active || reads >= line_count || read_addr !== expected_lines[reads])
                $fatal(1, "DTCM address mismatch age=%0d request=%0d expected=%0d got=%h",
                       age, reads, expected_lines[reads], read_addr);
            reads = reads + 1;
            total_reads = total_reads + 1;
        end
        if (dut.dma_ab_wr_en_w) begin
            expected = expected_chunk(writes, 0);
            if (!command_active || writes >= command_writes ||
                dut.dma_ab_wr_data_w !== expected ||
                dut.dma_ab_wr_reg_w !== dest[1:0] ||
                dut.dma_ab_wr_row_w !== writes[5:0])
                $fatal(1, "DMA data/destination mismatch age=%0d write=%0d", age, writes);
            if (dut.dma_ab_matrix_wr_en_w !== (!dest[2] && !scale_command) ||
                dut.dma_ab_scale_wr_en_w !== (!dest[2] && scale_command))
                $fatal(1, "Incorrect matrix destination routing");
            writes = writes + 1;
            total_writes = total_writes + 1;
        end
        if (done) begin
            if (!command_active || command_done || !done_mem || done_age !== age ||
                writes != command_writes || reads != line_count)
                $fatal(1, "Incorrect completion/data counts age=%0d writes=%0d reads=%0d", done_age, writes, reads);
            completions = completions + 1;
            command_done = 1;
        end
    end

    logic accepted_read;
    logic [11:0] accepted_addr;
    integer responses = 0;
    logic [3:0] units_read = 0;
    always @(posedge clk) if (rst_n) begin
        accepted_read = read_valid && read_ready;
        accepted_addr = read_addr;
        #3;
        if (rvalid !== accepted_read) $fatal(1, "DTCM response latency/valid mismatch");
        if (accepted_read) begin
            for (integer b = 0; b < 64; b++)
                if (rdata[b*8 +: 8] !== pattern(accepted_addr*64+b))
                    $fatal(1, "Actual DTCM response mismatch line=%h byte=%0d", accepted_addr, b);
            responses = responses + 1;
            units_read[accepted_addr[11:10]] = 1;
        end
    end

    logic probe_en = 0, probe_col = 0;
    logic [2:0] probe_reg = 0;
    logic [5:0] probe_row = 0;
    logic scale_probe0_en = 0, scale_probe1_en = 0;
    logic [1:0] scale_probe_reg = 0;
    logic scale_probe_bank = 0, scale_probe_kblock = 0;
    task automatic check_ab(
        input logic [2:0] reg_index, input integer offset,
        input integer row_count, input integer bytes_per_row, input integer byte_stride
    );
        logic [511:0] row_data;
        for (integer row = 0; row < row_count; row++) begin
            row_data = '0;
            for (integer b = 0; b < 64; b++)
                row_data[b*8 +: 8] = pattern(offset+row*byte_stride+b);
            for (integer half = 0; half < 2; half++) begin
                @(negedge clk);
                probe_en = 1; probe_reg = reg_index; probe_row = row; probe_col = half;
                @(posedge clk); #3;
                if (dut.ab_rd0_valid_w !== 1 || dut.ab_rd0_data_w !== row_data[half*256 +: 256])
                    $fatal(1, "Actual AB SRAM mismatch reg=%0d row=%0d half=%0d", reg_index, row, half);
                sram_reads = sram_reads + 1;
            end
        end
        @(negedge clk); probe_en = 0;
    endtask

    task automatic check_scale;
        logic [511:0] row_data;
        for (integer kblock = 0; kblock < command_rows; kblock++) begin
            row_data = expected_chunk(kblock, 0);
            for (integer bank = 0; bank < 2; bank++) begin
                @(negedge clk);
                scale_probe0_en = op == MEM_LD_AT;
                scale_probe1_en = op == MEM_LD_BT;
                scale_probe_reg = dest[1:0];
                scale_probe_bank = bank; scale_probe_kblock = kblock;
                @(posedge clk); #3;
                if (op == MEM_LD_AT) begin
                    if (dut.ab_scale_rd0_valid_w !== 1 ||
                        dut.ab_scale_rd0_data_w !== row_data[bank*256 +: 256])
                        $fatal(1, "Actual A scale SRAM mismatch kblock=%0d bank=%0d", kblock, bank);
                end else begin
                    if (dut.ab_scale_rd1_valid_w !== 1 ||
                        dut.ab_scale_rd1_data_w !== row_data[bank*256 +: 256])
                        $fatal(1, "Actual B scale SRAM mismatch kblock=%0d bank=%0d", kblock, bank);
                end
                sram_reads = sram_reads + 1;
            end
        end
        @(negedge clk); scale_probe0_en = 0; scale_probe1_en = 0;
    endtask

    task automatic run_load(
        input logic [3:0] operation, input logic [2:0] reg_index,
        input logic [6:0] rob_age, input logic [1:0] elem_width,
        input integer offset, input integer row_count, input integer col_count,
        input integer stride_bytes, input integer contention
    );
        integer watchdog;
        @(negedge clk);
        op = operation; dest = reg_index; age = rob_age; width = elem_width;
        base = {12'b0, DTCM_BASE} + offset;
        stride = stride_bytes; rows = row_count; cols = col_count;
        local_base = offset; command_rows = row_count;
        scale_command = operation == MEM_LD_AT || operation == MEM_LD_BT;
        row_bytes = scale_command ? col_count : col_count << elem_width;
        effective_stride = stride_bytes;
        line_count = row_count;
        for (integer row = 0; row < row_count; row++)
            expected_lines[row] = (offset + row*effective_stride) / 64;
        command_writes = row_count;
        writes = 0; reads = 0; command_done = 0; command_active = 1;
        traffic_unit = offset >> 16;
        if (contention == 2) traffic_unit = traffic_unit ^ 2'd1;
        traffic_mode = contention;
        mem_valid = 1;
        watchdog = 0;
        do begin
            @(posedge clk);
            watchdog = watchdog + 1;
            if (watchdog > 100) $fatal(1, "Command acceptance timeout");
        end while (!mem_ready);
        @(negedge clk); mem_valid = 0;
        watchdog = 0;
        while (!command_done) begin
            @(negedge clk);
            watchdog = watchdog + 1;
            if (watchdog > 500) $fatal(1, "Load timeout age=%0d", age);
        end
        traffic_mode = 0;
        if (scale_command) check_scale();
        else check_ab(dest, local_base, command_rows, row_bytes, effective_stride);
        command_active = 0;
        repeat (3) @(negedge clk);
        if (busy) $fatal(1, "Busy stuck after age=%0d", age);
        $display("PASS op=%0d reg=%0d age=%0d reads=%0d writes=%0d contention=%0d",
                 operation, reg_index, rob_age, reads, writes, contention);
    endtask

    initial begin
        // Only the idle PE read controls are forced; all data uses the real SRAM ports.
        force dut.pe_rs1_read_valid_w = probe_en;
        force dut.pe_rs1_reg_w = probe_reg;
        force dut.pe_rs1_addr_w = probe_row;
        force dut.pe_rs1_col_w = probe_col;
        force dut.pe_rs1_scale_read_valid_w = scale_probe0_en;
        force dut.pe_rs1_scale_reg_w = scale_probe_reg;
        force dut.pe_rs1_scale_bank_w = scale_probe_bank;
        force dut.pe_rs1_scale_kblock_w = scale_probe_kblock;
        force dut.pe_rs2_scale_read_valid_w = scale_probe1_en;
        force dut.pe_rs2_scale_reg_w = scale_probe_reg;
        force dut.pe_rs2_scale_bank_w = scale_probe_bank;
        force dut.pe_rs2_scale_kblock_w = scale_probe_kblock;
        repeat (4) @(negedge clk);
        rst_n = 1;
        for (integer unit_index = 0; unit_index < 4; unit_index++) begin
            for (integer line = 0; line < (unit_index == 3 ? 68 : 16); line++)
                preload(unit_index*1024+line);
            for (integer line = 1020; line < 1024; line++) preload(unit_index*1024+line);
        end
        run_load(MEM_LD_A, 0, 17, 0, 'h00000, 4, 64, 64, 0);
        run_load(MEM_LD_B, 2, 25, 1, 'h10000, 4, 32, 128, 1);
        run_load(MEM_LD_A, 1, 31, 0, 'h20000, 5, 32, 64, 2);
        // Scale LOAD forces byte elements; full 64B rows are retained in SRAM.
        run_load(MEM_LD_AT, 0, 61, 2, 'h30000, 2, 49, 64, 1);
        run_load(MEM_LD_BT, 2, 73, 1, 'h30080, 2, 64, 128, 2);
        repeat (5) @(negedge clk);
        if (busy || completions != 5 || stalls == 0 || same_grants == 0 || different_grants == 0 ||
            responses != total_reads || units_read !== 4'b1111)
            $fatal(1, "Missing completion/arbitration coverage");
        $display("PASS MatrixCore real-DTCM base=%h commands=%0d reads=%0d writes=%0d SRAM_reads=%0d same_stalls=%0d same_grants=%0d different_parallel=%0d",
                 DTCM_BASE, completions, total_reads, total_writes, sram_reads,
                 stalls, same_grants, different_grants);
        $finish;
    end

    initial begin
        #2000000;
        $fatal(1, "MatrixCore DTCM integration timeout");
    end
endmodule

`timescale 1ns/1ps

module dtcm_1mb_tb;
    logic clock = 1'b0;
    logic reset = 1'b1;
    logic [3:0] bank_enable0 = 4'hf;
    logic write0 = 1'b0;
    logic [14:0] addr0 = '0;
    logic [511:0] wdata0 = '0;
    logic [63:0] wmask0 = '0;
    wire ready0, rvalid0;
    wire [511:0] rdata0;
    logic valid1 = 1'b0;
    logic [13:0] addr1 = '0;
    wire ready1, rvalid1;
    wire [511:0] rdata1;
    logic valid2 = 1'b0;
    logic [13:0] addr2 = '0;
    logic [511:0] wdata2 = '0;
    wire ready2;
    logic valid3 = 1'b0;
    logic write3 = 1'b0;
    logic [14:0] addr3 = '0;
    logic [511:0] wdata3 = '0;
    wire ready3, rvalid3;
    wire [511:0] rdata3;
    logic [511:0] expected [0:17407];

    always #5 clock = ~clock;
    DTCM_1MB dut (.*);

    function automatic logic [511:0] pattern(input integer row);
        for (integer i = 0; i < 16; i++)
            pattern[i*32 +: 32] = 32'hc0010000 ^ (row * 32'h10001) ^ i;
    endfunction

    task automatic port0_write(input integer row);
        @(negedge clock);
        addr0 = row;
        write0 = 1'b1;
        bank_enable0 = 4'hf;
        wdata0 = pattern(row);
        wmask0 = '1;
        @(posedge clock);
        if (!ready0) $fatal(1, "port 0 write was not accepted at row %0d", row);
        expected[row] = wdata0;
    endtask

    task automatic port0_read(input integer row);
        logic accepted;
        @(negedge clock);
        addr0 = row;
        write0 = 1'b0;
        bank_enable0 = 4'hf;
        #1 accepted = ready0;
        @(posedge clock);
        #1;
        if (!accepted || !rvalid0) $fatal(1, "port 0 read response missing at row %0d", row);
        if (rdata0 !== expected[row]) $fatal(1, "port 0 data mismatch at row %0d", row);
    endtask

    task automatic matrix_read(input integer row);
        logic accepted;
        @(negedge clock);
        valid1 = 1'b1;
        addr1 = row;
        do begin
            accepted = ready1;
            @(posedge clock);
            #1;
        end while (!accepted);
        if (!rvalid1) $fatal(1, "matrix read response missing at row %0d", row);
        if (rdata1 !== expected[row]) $fatal(1, "matrix data mismatch at row %0d", row);
        @(negedge clock);
        valid1 = 1'b0;
    endtask

    task automatic tma_write(input integer row, input logic [511:0] data);
        logic accepted;
        @(negedge clock);
        valid3 = 1'b1;
        write3 = 1'b1;
        addr3 = row;
        wdata3 = data;
        do begin
            #1 accepted = ready3;
            @(posedge clock);
        end while (!accepted);
        expected[row] = data;
        @(negedge clock);
        valid3 = 1'b0;
        write3 = 1'b0;
    endtask

    task automatic tma_read(input integer row);
        logic accepted;
        @(negedge clock);
        valid3 = 1'b1;
        write3 = 1'b0;
        addr3 = row;
        do begin
            #1 accepted = ready3;
            @(posedge clock);
            #1;
        end while (!accepted);
        if (!rvalid3) $fatal(1, "TMA read response missing at row %0d", row);
        if (rdata3 !== expected[row])
            $fatal(1, "TMA data mismatch at row %0d", row);
        @(negedge clock);
        valid3 = 1'b0;
    endtask

    // LSU 仍保留逐字节写掩码语义，矩阵和 TMA 则固定整行写入。
    task automatic masked_write(input integer row);
        logic accepted;
        logic [511:0] data;
        logic [63:0] mask;
        data = ~expected[row];
        mask = 64'h8001_8421_4218_1001;
        @(negedge clock);
        bank_enable0 = 4'hf;
        write0 = 1'b1;
        addr0 = 15'(row);
        wdata0 = data;
        wmask0 = mask;
        do begin
            #1 accepted = ready0;
            @(posedge clock);
        end while (!accepted);
        for (integer byte_idx = 0; byte_idx < 64; byte_idx++) begin
            if (mask[byte_idx]) expected[row][byte_idx*8 +: 8] = data[byte_idx*8 +: 8];
        end
        @(negedge clock);
        valid2 = 1'b0;
        bank_enable0 = 4'b0000;
        write0 = 1'b0;
        port0_read(row);
        tma_read(row);
    endtask

    task automatic matrix_write(input integer row);
        logic accepted;
        @(negedge clock);
        bank_enable0 = 4'b0000;
        valid2 = 1'b1;
        addr2 = 14'(row);
        wdata2 = ~expected[row];
        do begin
            #1 accepted = ready2;
            @(posedge clock);
        end while (!accepted);
        expected[row] = wdata2;
        @(negedge clock);
        valid2 = 1'b0;
        port0_read(row);
        tma_read(row);
        matrix_read(row);
    endtask

    initial begin
        integer rows [0:5];
        rows[0] = 0;
        rows[1] = 4095;
        rows[2] = 4096;
        rows[3] = 16383;
        rows[4] = 16384;
        rows[5] = 17407;
        repeat (3) @(negedge clock);
        reset = 1'b0;
        for (integer i = 0; i < 6; i++) port0_write(rows[i]);
        for (integer i = 0; i < 4; i++) begin
            port0_read(rows[i]);
            matrix_read(rows[i]);
        end
        for (integer i = 4; i < 6; i++) port0_read(rows[i]);

        // TMA's unified 64-byte port reaches both matrix and scalar SRAMs.
        tma_write(14'd37, pattern(37));
        tma_read(14'd37);
        tma_write(15'd16421, pattern(16421));
        tma_read(15'd16421);
        port0_read(16421);

        // 覆盖四个矩阵单元和标量区边界，确认无 mask 的 TMA 写入更新全部 64B。
        for (integer i = 0; i < 6; i++) begin
            tma_write(rows[i], ~expected[rows[i]]);
            tma_read(rows[i]);
            port0_read(rows[i]);
        end
        port0_write(8192);
        port0_read(8192);
        tma_write(8192, ~expected[8192]);
        tma_read(8192);
        port0_read(8192);
        masked_write(4096);
        masked_write(16421);
        for (integer i = 0; i < 4; i++) matrix_write(rows[i]);
        matrix_write(8192);

        // Port 0 and TMA serialize when both target the scalar SRAM.
        begin
            logic first_port0, first_tma;
            @(negedge clock);
            addr0 = 15'd16421;
            write0 = 1'b0;
            bank_enable0 = 4'hf;
            valid3 = 1'b1;
            write3 = 1'b0;
            addr3 = 15'd16421;
            #1;
            first_port0 = ready0;
            first_tma = ready3;
            if (first_port0 == first_tma)
                $fatal(1, "scalar SRAM arbitration must grant exactly one request");
            @(posedge clock);
            #1;
            if (first_port0 && (!rvalid0 || rdata0 !== expected[16421]))
                $fatal(1, "port 0 scalar read lost arbitration response");
            if (first_tma && (!rvalid3 || rdata3 !== expected[16421]))
                $fatal(1, "TMA scalar read lost arbitration response");

            @(negedge clock);
            if (first_port0) bank_enable0 = 4'b0000;
            else valid3 = 1'b0;
            #1;
            if (first_port0 && !ready3)
                $fatal(1, "TMA scalar request did not proceed after port 0");
            if (first_tma && !ready0)
                $fatal(1, "port 0 scalar request did not proceed after TMA");
            @(posedge clock);
            #1;
            if (first_port0 && (!rvalid3 || rdata3 !== expected[16421]))
                $fatal(1, "TMA scalar read response missing after arbitration");
            if (first_tma && (!rvalid0 || rdata0 !== expected[16421]))
                $fatal(1, "port 0 scalar read response missing after arbitration");
            @(negedge clock);
            bank_enable0 = 4'hf;
            valid3 = 1'b0;
        end

        // Same cycle: scalar-only port 0 row and matrix read/write on unit 0.
        @(negedge clock);
        addr0 = 15'd16384;
        write0 = 1'b0;
        bank_enable0 = 4'hf;
        valid1 = 1'b1;
        addr1 = 14'd0;
        valid2 = 1'b1;
        addr2 = 14'd4096;
        wdata2 = ~expected[4096];
        @(posedge clock);
        if (!ready0 || !ready1 || !ready2)
            $fatal(1, "independent scalar/matrix traffic did not proceed");
        $display("PASS DTCM_1MB matrix/TMA full-row writes, LSU byte masks and port arbitration");
        $finish;
    end

    initial begin
        #1000000;
        $fatal(1, "DTCM_1MB timeout");
    end
endmodule

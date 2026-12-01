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
    logic [63:0] wmask2 = '0;
    wire ready2;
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
        accepted = ready0;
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
        wmask2 = '1;
        @(posedge clock);
        if (!ready0 || !ready1 || !ready2)
            $fatal(1, "independent scalar/matrix traffic did not proceed");
        $display("PASS DTCM_1MB matrix/scalar boundaries and parallel ports");
        $finish;
    end

    initial begin
        #1000000;
        $fatal(1, "DTCM_1MB timeout");
    end
endmodule

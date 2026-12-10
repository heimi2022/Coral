`timescale 1ns/1ps

module ab_scale_reg_tb;
    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;
    logic dma_wr_en_i = 0;
    logic [1:0] dma_wr_reg_i = 0;
    logic dma_wr_kblock_i = 0;
    logic [511:0] dma_wr_data_i = 0;
    logic rd0_en_i = 0, rd1_en_i = 0;
    logic [1:0] rd0_reg_i = 0, rd1_reg_i = 0;
    logic rd0_row_i = 0, rd1_row_i = 0;
    logic rd0_kblock_i = 0, rd1_kblock_i = 0;
    wire rd0_valid_o, rd1_valid_o;
    wire [255:0] rd0_scale_o, rd1_scale_o;
    logic [511:0] expected [0:3][0:1];
    integer checks = 0;
    integer seed = 32'h1234abcd;

    ABScaleReg dut (.*);

    task automatic step;
        logic accept0, accept1;
        logic [255:0] want0, want1, held0, held1;
        accept0 = rst_n && rd0_en_i &&
            !(dma_wr_en_i && dma_wr_reg_i == rd0_reg_i);
        accept1 = rst_n && rd1_en_i &&
            !(dma_wr_en_i && dma_wr_reg_i == rd1_reg_i) &&
            !(rd0_en_i && rd0_reg_i == rd1_reg_i && rd0_row_i == rd1_row_i);
        want0 = accept0 ? expected[rd0_reg_i][rd0_kblock_i][rd0_row_i*256 +: 256] : 256'b0;
        want1 = accept1 ? expected[rd1_reg_i][rd1_kblock_i][rd1_row_i*256 +: 256] : 256'b0;
        held0 = rd0_scale_o; held1 = rd1_scale_o;
        #1;
        if (rd0_scale_o !== held0 || rd1_scale_o !== held1)
            $fatal(1, "Read output changed before clock edge check=%0d", checks);
        @(posedge clk);
        #2;
        if (rd0_valid_o !== accept0 || rd1_valid_o !== accept1 ||
            rd0_scale_o !== want0 || rd1_scale_o !== want1)
            $fatal(1, "Scale read/arbitration mismatch check=%0d", checks);
        if (dma_wr_en_i) expected[dma_wr_reg_i][dma_wr_kblock_i] = dma_wr_data_i;
        checks++;
        @(negedge clk);
    endtask

    task automatic scan_all;
        dma_wr_en_i = 0; rd0_en_i = 1; rd1_en_i = 1;
        // Exhaust all selector pairs, including same bank with different K blocks.
        for (integer a = 0; a < 16; a++) begin
            for (integer b = 0; b < 16; b++) begin
                {rd0_reg_i, rd0_kblock_i, rd0_row_i} = 4'(a);
                {rd1_reg_i, rd1_kblock_i, rd1_row_i} = 4'(b);
                step();
            end
        end
    endtask

    initial begin
        @(negedge clk);
        step();
        rst_n = 1;
        for (integer r = 0; r < 4; r++) begin
            for (integer k = 0; k < 2; k++) begin
                dma_wr_en_i = 1; dma_wr_reg_i = 2'(r); dma_wr_kblock_i = 1'(k);
                for (integer b = 0; b < 64; b++)
                    dma_wr_data_i[b*8 +: 8] = 8'(r*67 + k*31 + b*13);
                step();
            end
        end
        scan_all();
        // DMA blocks either reader of the target reg, even for another K block.
        for (integer r = 0; r < 4; r++) begin
            for (integer a = 0; a < 16; a++) begin
                for (integer b = 0; b < 16; b++) begin
                    dma_wr_en_i = 1; dma_wr_reg_i = 2'(r);
                    dma_wr_kblock_i = 1'(a);
                    dma_wr_data_i = {16{32'(r*1024 + a*16 + b)}};
                    {rd0_reg_i, rd0_kblock_i, rd0_row_i} = 4'(a);
                    {rd1_reg_i, rd1_kblock_i, rd1_row_i} = 4'(b);
                    step();
                end
            end
        end
        for (integer cycle = 0; cycle < 1000; cycle++) begin
            dma_wr_en_i = 1'($random(seed)); dma_wr_reg_i = 2'($random(seed));
            dma_wr_kblock_i = 1'($random(seed));
            for (integer w = 0; w < 16; w++)
                dma_wr_data_i[w*32 +: 32] = $random(seed);
            rd0_en_i = 1'($random(seed)); rd1_en_i = 1'($random(seed));
            {rd0_reg_i, rd0_kblock_i, rd0_row_i} = 4'($random(seed));
            {rd1_reg_i, rd1_kblock_i, rd1_row_i} = 4'($random(seed));
            step();
        end
        scan_all();
        rd0_en_i = 0; rd1_en_i = 0;
        step();
        rst_n = 0;
        step();
        rst_n = 1;
        scan_all();
        $display("PASS ABScaleReg: selectors, arbitration, random traffic, latency and reset retention checks=%0d", checks);
        $finish;
    end

    initial begin
        #100000;
        $fatal(1, "ABScaleReg test timeout");
    end
endmodule

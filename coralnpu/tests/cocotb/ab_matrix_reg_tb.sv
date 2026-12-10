`timescale 1ns/1ps

module ab_matrix_reg_tb;
    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;
    logic dma_en = 0;
    logic [1:0] dma_reg = 0;
    logic [5:0] dma_row = 0;
    logic [511:0] dma_data = 0;
    logic rd0_en = 0, rd1_en = 0;
    logic [1:0] rd0_reg = 0, rd1_reg = 0;
    logic rd0_col = 0, rd1_col = 0;
    logic [5:0] rd0_addr = 0, rd1_addr = 0;
    wire rd0_valid, rd1_valid;
    wire [255:0] rd0_data, rd1_data;
    logic [511:0] expected [0:3][0:63];
    integer checks = 0;
    integer seed = 32'h2b6432;

    ABMatrixReg dut (
        .clk(clk), .rst_n(rst_n),
        .dma_wr_en_i(dma_en), .dma_wr_reg_i(dma_reg),
        .dma_wr_row_i(dma_row), .dma_wr_data_i(dma_data),
        .rd0_en_i(rd0_en), .rd0_reg_i(rd0_reg), .rd0_col_i(rd0_col),
        .rd0_addr_i(rd0_addr), .rd0_valid_o(rd0_valid), .rd0_data_o(rd0_data),
        .rd1_en_i(rd1_en), .rd1_reg_i(rd1_reg), .rd1_col_i(rd1_col),
        .rd1_addr_i(rd1_addr), .rd1_valid_o(rd1_valid), .rd1_data_o(rd1_data)
    );

    task automatic step;
        logic accept0, accept1;
        logic [255:0] want0, want1;
        accept0 = rst_n && rd0_en && !(dma_en && dma_reg == rd0_reg);
        accept1 = rst_n && rd1_en && !(dma_en && dma_reg == rd1_reg) &&
                  !(rd0_en && rd0_reg == rd1_reg);
        want0 = accept0 ? expected[rd0_reg][rd0_addr][rd0_col*256 +: 256] : 256'b0;
        want1 = accept1 ? expected[rd1_reg][rd1_addr][rd1_col*256 +: 256] : 256'b0;
        @(posedge clk);
        #2;
        if (rd0_valid !== accept0 || rd1_valid !== accept1)
            $fatal(1, "Read acceptance/latency mismatch check=%0d", checks);
        if (rd0_data !== want0 || rd1_data !== want1)
            $fatal(1, "Read data mismatch check=%0d rd0=%0d/%0d/%0d rd1=%0d/%0d/%0d",
                   checks, rd0_reg, rd0_addr, rd0_col, rd1_reg, rd1_addr, rd1_col);
        if (dma_en) expected[dma_reg][dma_row] = dma_data;
        checks++;
        @(negedge clk);
    endtask

    task automatic scan_all;
        dma_en = 0;
        rd0_en = 1;
        rd1_en = 1;
        for (integer reg_idx = 0; reg_idx < 4; reg_idx++) begin
            for (integer row = 0; row < 64; row++) begin
                for (integer col = 0; col < 2; col++) begin
                    rd0_reg = reg_idx;
                    rd0_addr = row;
                    rd0_col = col;
                    rd1_reg = (reg_idx + 1) % 4;
                    rd1_addr = 63 - row;
                    rd1_col = !col;
                    step();
                end
            end
        end
    endtask

    initial begin
        @(negedge clk);
        step();
        rst_n = 1;
        // Fill all registers with distinct row/lane patterns, without read bypass.
        for (integer reg_idx = 0; reg_idx < 4; reg_idx++) begin
            for (integer row = 0; row < 64; row++) begin
                dma_en = 1;
                dma_reg = reg_idx;
                dma_row = row;
                for (integer b = 0; b < 64; b++)
                    dma_data[b*8 +: 8] = (reg_idx * 67 + row * 37 + b * 13) & 255;
                step();
            end
        end
        scan_all();
        // Same-register reads still serialize, even on opposite half-row banks.
        rd0_reg = 2; rd1_reg = 2;
        rd0_addr = 31; rd1_addr = 32;
        rd0_col = 0; rd1_col = 1;
        step();
        rd0_en = 0;
        step();
        // DMA blocks only its target register; the other read port can proceed.
        dma_en = 1; dma_reg = 2; dma_row = 32; dma_data = '1;
        rd0_en = 1; rd0_reg = 2; rd1_reg = 3;
        step();
        dma_reg = 3;
        step();
        dma_reg = 2; rd1_reg = 2;
        step();
        // Mixed writes, bank switches and collisions use a deterministic seed.
        for (integer cycle = 0; cycle < 1000; cycle++) begin
            dma_en = ($random(seed) & 3) == 0;
            dma_reg = $random(seed);
            dma_row = $random(seed);
            for (integer word_idx = 0; word_idx < 16; word_idx++)
                dma_data[word_idx*32 +: 32] = $random(seed);
            rd0_en = $random(seed); rd1_en = $random(seed);
            rd0_reg = $random(seed); rd1_reg = $random(seed);
            rd0_addr = $random(seed); rd1_addr = $random(seed);
            rd0_col = $random(seed); rd1_col = $random(seed);
            step();
        end
        scan_all();
        dma_en = 0; rd0_en = 0; rd1_en = 0;
        step();
        rst_n = 0;
        step();
        rst_n = 1;
        scan_all();
        $display("PASS ABMatrixReg compiler SRAM: all registers/rows/halves, arbitration, random traffic, reset retention checks=%0d", checks);
        $finish;
    end

    initial begin
        #100000;
        $fatal(1, "ABMatrixReg test timeout");
    end
endmodule

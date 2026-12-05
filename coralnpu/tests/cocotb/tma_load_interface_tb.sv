`timescale 1ns/1ps

module tma_load_interface_tb;
    logic clk = 0;
    always #5 clk = !clk;
    logic rst_n = 0;
    logic load_valid = 0, load_ready;
    logic [25:0] ddr_line = 26'h2048d00, ddr_stride_lines = 26'd2;
    logic [14:0] dtcm_line = 15'h402;
    logic [9:0] stride_lines = 10'd8, rows = 10'd2;
    logic [7:0] blocks = 8'd2;
    logic done_valid, done_ready = 0, done_fault;
    logic write_valid, write_ready = 0;
    logic [14:0] write_addr;
    logic [511:0] write_data;
    logic arvalid, arready = 0, rvalid = 0, rready, rlast = 0;
    logic [31:0] araddr;
    logic [7:0] arlen;
    logic [2:0] arsize;
    logic [1:0] arburst;
    logic [511:0] rdata = 0;
    integer writes = 0, requests = 0, cycles = 0;
    logic stalled = 0;
    logic [14:0] stalled_addr;
    logic [511:0] stalled_data;

    TMALoad dut (
        .clk(clk), .rst_n(rst_n), .load_valid_i(load_valid), .load_ready_o(load_ready),
        .load_ddr_line_i(ddr_line), .load_ddr_stride_lines_i(ddr_stride_lines),
        .load_dtcm_line_i(dtcm_line), .load_dtcm_stride_lines_i(stride_lines),
        .load_rows_i(rows), .load_row_blocks_i(blocks),
        .done_valid_o(done_valid), .done_ready_i(done_ready),
        .done_fault_o(done_fault),
        .dtcm_write_valid_o(write_valid), .dtcm_write_ready_i(write_ready),
        .dtcm_write_addr_o(write_addr), .dtcm_write_data_o(write_data),
        .m_axi_arvalid_o(arvalid), .m_axi_arready_i(arready), .m_axi_araddr_o(araddr),
        .m_axi_arlen_o(arlen), .m_axi_arsize_o(arsize), .m_axi_arburst_o(arburst),
        .m_axi_rvalid_i(rvalid), .m_axi_rready_o(rready), .m_axi_rid_i(1'b0),
        .m_axi_rdata_i(rdata), .m_axi_rresp_i(2'b0), .m_axi_rlast_i(rlast)
    );

    always @(posedge clk) begin
        if (!rst_n) begin
            writes <= 0;
            requests <= 0;
            stalled <= 0;
        end else begin
            cycles <= cycles + 1;
            if (cycles > 200) $fatal(1, "Timeout");
            if (arvalid && arready) requests <= requests + 1;
            if (stalled && (!write_valid || write_addr !== stalled_addr ||
                write_data !== stalled_data))
                $fatal(1, "DTCM request changed under backpressure");
            stalled <= write_valid && !write_ready;
            if (write_valid && !write_ready) begin
                stalled_addr <= write_addr;
                stalled_data <= write_data;
            end
            if (write_valid && write_ready) begin
                if (write_addr !== 15'(15'h402 + (writes / 2) * 8 + writes % 2) ||
                    write_data !== {16{32'(writes + 1)}})
                    $fatal(1, "DTCM output mismatch at beat %0d", writes);
                writes <= writes + 1;
            end
            if (done_valid && (writes != 4 || done_fault))
                $fatal(1, "Wrong or premature completion");
        end
    end

    initial begin
        if ($bits(dut.load_ddr_line_i) != 26 || $bits(dut.load_ddr_stride_lines_i) != 26 ||
            $bits(dut.issue_line) != 26 || $bits(dut.issue_stride_lines_q) != 26 ||
            $bits(dut.u_axi_read_burst_ctrl.burst_line_i) != 26)
            $fatal(1, "DDR line address/stride must use 26bit encoding");
        repeat (3) @(negedge clk);
        rst_n = 1;
        load_valid = 1;
        @(posedge clk);
        @(negedge clk);
        load_valid = 0;
        // 上游参数切换不能影响当前命令。
        ddr_line = '1;
        ddr_stride_lines = '1;
        dtcm_line = '1;
        stride_lines = '1;
        rows = '1;
        blocks = '1;
        wait (arvalid);
        repeat (4) begin
            @(negedge clk);
            if (!arvalid || araddr !== 32'h81234000 || arlen != 1 || arsize != 6 || arburst != 1)
                $fatal(1, "Command snapshot or AXI request mismatch");
        end
        arready = 1;
        @(posedge clk);
        @(negedge clk);
        fork
            begin
                for (integer beat = 0; beat < 4; beat++) begin
                    rvalid = 1;
                    rdata = {16{32'(beat + 1)}};
                    rlast = beat % 2 == 1;
                    do @(posedge clk); while (!rready);
                    @(negedge clk);
                end
                rvalid = 0;
                rlast = 0;
            end
            begin
                repeat (10) @(negedge clk);
                for (integer i = 0; i < 16; i++) begin
                    write_ready = i % 3 != 0;
                    @(negedge clk);
                end
                write_ready = 1;
            end
        join
        wait (done_valid);
        repeat (5) begin
            @(negedge clk);
            if (!done_valid || load_ready || requests != 2)
                $fatal(1, "Completion was not held under backpressure");
        end
        done_ready = 1;
        @(posedge clk);
        @(negedge clk);
        if (done_valid || !load_ready) $fatal(1, "Completion handshake did not release engine");

        // 新接口的高位必须保留：1023 行、255 块、超过 16bit 的 DDR stride。
        done_ready = 0;
        arready = 0;
        ddr_line = 26'h2400000;
        ddr_stride_lines = 26'h400;
        dtcm_line = 15'h4000;
        stride_lines = 10'h3ff;
        rows = 10'h3ff;
        blocks = 8'hff;
        load_valid = 1;
        @(posedge clk);
        @(negedge clk);
        load_valid = 0;
        wait (arvalid);
        #1;
        if (dut.issue_rows_left_q != 1023 || dut.row_blocks_q != 255 ||
            dut.issue_stride_lines_q != 26'h400 || dut.dtcm_row_base_q != 15'h4000 ||
            dut.dtcm_stride_lines_q != 1023 || araddr != 32'h90000000 || arlen != 63)
            $fatal(1, "New command fields were truncated");
        @(negedge clk);
        rst_n = 0;
        repeat (2) @(negedge clk);
        if (arvalid || write_valid || done_valid || !load_ready) $fatal(1, "Reset failed");
        $display("PASS: TMALoad interface, operand snapshots, DTCM/completion backpressure and field widths");
        $finish;
    end
endmodule

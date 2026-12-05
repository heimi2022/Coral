`timescale 1ns/1ps

module tma_load_receive_tb;
    logic clk = 0;
    always #5 clk = !clk;
    logic rst_n = 0;
    logic load_valid = 0, load_ready;
    logic [9:0] rows = 0;
    logic [7:0] blocks = 0;
    logic done_valid, done_ready = 0, done_fault;
    logic write_valid, write_ready;
    logic [14:0] write_addr;
    logic [511:0] write_data;
    logic arvalid, rvalid, rready, rlast;
    logic [7:0] arlen;
    logic [31:0] araddr;
    logic [511:0] rdata;
    logic [1:0] rresp;
    integer burst_beats [0:31];
    integer head = 0, tail = 0, response_beat = 0;
    integer cycle = 0, release_cycle = 0;
    integer response_count = 0, write_count = 0;
    integer error_beat = -1, expected_writes = 0, total_blocks = 0;
    integer write_run = 0, peak_write_run = 0;
    integer last_write_wait = 0;
    logic hold_last = 0, force_stall = 0;
    logic write_stalled = 0;
    logic [14:0] held_addr;
    logic [511:0] held_data;

    TMALoad dut (
        .clk(clk), .rst_n(rst_n), .load_valid_i(load_valid), .load_ready_o(load_ready),
        .load_ddr_line_i(26'h2000000), .load_ddr_stride_lines_i(26'd64),
        .load_dtcm_line_i(15'h4400), .load_dtcm_stride_lines_i(10'd128),
        .load_rows_i(rows), .load_row_blocks_i(blocks),
        .done_valid_o(done_valid), .done_ready_i(done_ready), .done_fault_o(done_fault),
        .dtcm_write_valid_o(write_valid), .dtcm_write_ready_i(write_ready),
        .dtcm_write_addr_o(write_addr), .dtcm_write_data_o(write_data),
        .m_axi_arvalid_o(arvalid), .m_axi_arready_i(1'b1), .m_axi_araddr_o(araddr),
        .m_axi_arlen_o(arlen), .m_axi_rvalid_i(rvalid), .m_axi_rready_o(rready),
        .m_axi_rid_i(1'b0), .m_axi_rdata_i(rdata), .m_axi_rresp_i(rresp),
        .m_axi_rlast_i(rlast)
    );

    // 无 R 通道人为气泡，用连续数据检验流水吞吐量和 FIFO 预留空间。
    assign rvalid = head < tail;
    assign rlast = response_beat + 1 == burst_beats[head];
    assign rdata = {16{32'(response_count + 1)}};
    assign rresp = response_count == error_beat ? 2'b10 : 2'b00;
    assign write_ready = !force_stall && cycle >= release_cycle &&
        !(hold_last && write_count == total_blocks - 1 && last_write_wait < 20);

    always @(posedge clk) begin
        if (!rst_n) begin
            cycle <= 0;
            head <= 0;
            tail <= 0;
            response_beat <= 0;
            response_count <= 0;
            write_count <= 0;
            write_run <= 0;
            peak_write_run <= 0;
            last_write_wait <= 0;
            write_stalled <= 0;
        end else begin
            cycle <= cycle + 1;
            if (arvalid) begin
                if (araddr !== 32'h80000000 + 32'(tail * 4096) || arlen != blocks - 1)
                    $fatal(1, "Unexpected AXI request");
                burst_beats[tail] <= int'(arlen) + 1;
                tail <= tail + 1;
            end
            if (rvalid && rready) begin
                response_count <= response_count + 1;
                if (rlast) begin
                    head <= head + 1;
                    response_beat <= 0;
                end else response_beat <= response_beat + 1;
            end
            if (write_stalled && (!write_valid || write_addr !== held_addr ||
                write_data !== held_data))
                $fatal(1, "Stalled write changed, including on AXI error");
            write_stalled <= write_valid && !write_ready;
            if (write_valid && !write_ready) begin
                held_addr <= write_addr;
                held_data <= write_data;
                if (hold_last && write_count == total_blocks - 1)
                    last_write_wait <= last_write_wait + 1;
            end
            if (write_valid && write_ready) begin
                if (write_count >= expected_writes ||
                    write_addr !== 15'('h4400 + (write_count / int'(blocks)) * 128 +
                                       write_count % int'(blocks)) ||
                    write_data !== {16{32'(write_count + 1)}})
                    $fatal(1, "Incorrect DTCM block %0d", write_count);
                write_count <= write_count + 1;
                write_run <= write_run + 1;
                if (write_run + 1 > peak_write_run) peak_write_run <= write_run + 1;
            end else write_run <= 0;
            if (dut.write_fifo_count_q > 2 ||
                (dut.write_fifo_push && dut.pending_writes_fifo.full_o))
                $fatal(1, "FIFO reservation overflow");
            if (done_valid && (done_fault !== (error_beat >= 0) ||
                write_count != expected_writes || response_count != total_blocks || head != tail))
                $fatal(1, "Premature or incorrect completion");
        end
    end

    task automatic reset_engine;
        begin
            @(negedge clk);
            rst_n = 0;
            load_valid = 0;
            done_ready = 0;
            repeat (3) @(negedge clk);
            if (write_valid || done_valid || !load_ready || arvalid)
                $fatal(1, "Reset did not clear in-flight data");
            rst_n = 1;
        end
    endtask

    task automatic start_case(input integer nrows, nblocks, bad_beat, stall_cycles,
                              input logic stall_last, reset_before = 1);
        begin
            if (reset_before) begin
                reset_engine();
            end else begin
                @(negedge clk);
                if (!load_ready || head != tail)
                    $fatal(1, "Previous command has not drained");
                // 不复位 DUT，单独重置测试参考计数，检查错误状态不会泄漏到下一命令。
                head = 0;
                tail = 0;
                response_beat = 0;
                response_count = 0;
                write_count = 0;
                write_run = 0;
                peak_write_run = 0;
                last_write_wait = 0;
            end
            rows = 10'(nrows);
            blocks = 8'(nblocks);
            total_blocks = nrows * nblocks;
            error_beat = bad_beat;
            // 控制器在 burst 尾拍上报聚合错误；此前的块可能已写出，不能回滚。
            expected_writes = bad_beat < 0 ? total_blocks :
                ((bad_beat / nblocks) + 1) * nblocks - 1;
            release_cycle = cycle + stall_cycles;
            hold_last = stall_last;
            force_stall = 0;
            load_valid = 1;
            @(posedge clk);
            @(negedge clk);
            load_valid = 0;
        end
    endtask

    task automatic finish_case;
        begin
            wait (done_valid);
            repeat (5) begin
                @(negedge clk);
                if (!done_valid || load_ready)
                    $fatal(1, "Completion not held");
            end
            done_ready = 1;
            @(posedge clk);
            @(negedge clk);
            done_ready = 0;
            if (done_valid || !load_ready) $fatal(1, "Engine did not release command");
            $display("PASS receive: rows=%0d blocks=%0d error_beat=%0d writes=%0d peak_run=%0d",
                rows, blocks, error_beat, write_count, peak_write_run);
        end
    endtask

    initial begin
        start_case(1, 64, -1, 0, 0);
        finish_case();
        if (peak_write_run != 64) $fatal(1, "Failed to sustain one 64B write per cycle");
        start_case(3, 8, -1, 80, 1);
        finish_case();
        if (last_write_wait < 20) $fatal(1, "Last-write backpressure not exercised");
        start_case(3, 1, 0, 40, 0);
        finish_case();
        start_case(3, 2, 1, 80, 0);
        // 错误已到达，但背压中的队头写请求必须仍然存在，且不能提前完成。
        wait (dut.recv_cmd_fault_seen);
        @(negedge clk);
        if (!write_valid || done_valid || write_count != 0)
            $fatal(1, "Error cancelled a stalled write");
        finish_case();
        start_case(3, 4, 5, 0, 0);
        finish_case();
        start_case(3, 4, 11, 0, 0);
        finish_case();
        start_case(1, 8, -1, 0, 0, 0);
        finish_case();

        // FIFO 满且仍有 AXI 请求在途时复位，然后重新执行正常命令。
        start_case(3, 8, -1, 0, 0);
        force_stall = 1;
        wait (dut.write_fifo_count_q == 2);
        start_case(1, 8, -1, 0, 0);
        finish_case();
        $display("PASS: receive FIFO throughput, stalls, error drain, completion and in-flight reset");
        $finish;
    end

    initial begin
        #100000;
        $fatal(1, "Timeout");
    end
endmodule

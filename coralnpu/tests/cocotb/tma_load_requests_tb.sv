`timescale 1ns/1ps

module tma_load_requests_tb #(
    parameter integer OUTSTANDING_DEPTH = 4
);
    logic clk = 0;
    always #5 clk = !clk;
    logic rst_n = 0;
    logic load_valid = 0, load_ready;
    logic [25:0] ddr_line = 0, ddr_stride_lines = 0;
    logic [14:0] dtcm_line = 0;
    logic [9:0] stride_lines = 0, rows = 0;
    logic [7:0] blocks = 0;
    logic done_valid, done_ready = 0, done_fault;
    logic write_valid, write_ready;
    logic [14:0] write_addr;
    logic [511:0] write_data;
    logic arvalid, arready, rvalid, rready, rlast;
    logic [31:0] araddr;
    logic [7:0] arlen;
    logic [2:0] arsize;
    logic [1:0] arburst;
    logic [511:0] rdata;
    logic [31:0] burst_addresses [0:8191];
    integer burst_beats [0:8191];
    integer head = 0, tail = 0, response_beat = 0;
    integer cycle = 0, release_cycle = 0;
    integer case_rows, case_blocks, case_dtcm_stride;
    logic [31:0] case_base, case_stride;
    logic [14:0] case_dtcm_base;
    integer expect_row, expect_offset, request_count, response_count, write_count;
    integer request_rows [0:8191], request_offsets [0:8191], request_lengths [0:8191];
    integer expected_requests, peak_outstanding;
    integer expected_outstanding = 0;
    integer simultaneous_updates = 0;
    logic expected_command_last = 0;
    logic request_stalled = 0, write_stalled = 0, burst_stalled = 0;
    logic [31:0] held_araddr;
    logic [25:0] held_burstline;
    logic [7:0] held_arlen;
    logic [6:0] held_burstblocks;
    logic held_burstlast;
    logic [14:0] held_writeaddr;
    logic [511:0] held_writedata;
    wire [31:0] response_address = burst_addresses[head] + 32'(response_beat * 64);

    TMALoad #(.READ_OUTSTANDING_DEPTH(OUTSTANDING_DEPTH)) dut (
        .clk(clk), .rst_n(rst_n), .load_valid_i(load_valid), .load_ready_o(load_ready),
        .load_ddr_line_i(ddr_line), .load_ddr_stride_lines_i(ddr_stride_lines),
        .load_dtcm_line_i(dtcm_line), .load_dtcm_stride_lines_i(stride_lines),
        .load_rows_i(rows), .load_row_blocks_i(blocks),
        .done_valid_o(done_valid), .done_ready_i(done_ready), .done_fault_o(done_fault),
        .dtcm_write_valid_o(write_valid), .dtcm_write_ready_i(write_ready),
        .dtcm_write_addr_o(write_addr), .dtcm_write_data_o(write_data),
        .m_axi_arvalid_o(arvalid), .m_axi_arready_i(arready), .m_axi_araddr_o(araddr),
        .m_axi_arlen_o(arlen), .m_axi_arsize_o(arsize), .m_axi_arburst_o(arburst),
        .m_axi_rvalid_i(rvalid), .m_axi_rready_o(rready), .m_axi_rid_i(1'b0),
        .m_axi_rdata_i(rdata), .m_axi_rresp_i(2'b0), .m_axi_rlast_i(rlast)
    );

    // 固定同 ID 按序返回，先延迟整条响应流，以验证无需等返回就能继续发 AR。
    assign arready = cycle % 5 != 0 && cycle % 5 != 1;
    assign rvalid = head < tail && cycle >= release_cycle && cycle % 7 != 0;
    assign rlast = response_beat + 1 == burst_beats[head];
    assign rdata = {16{response_address}};
    assign write_ready = cycle % 11 >= 4;

    always @(posedge clk) begin : monitor
        integer beats, page_beats, available, row_id, block_id;
        logic [31:0] expected_address;
        if (!rst_n) begin
            cycle <= 0;
            head <= 0;
            tail <= 0;
            response_beat <= 0;
            request_stalled <= 0;
            write_stalled <= 0;
            burst_stalled <= 0;
            expected_outstanding = 0;
            simultaneous_updates = 0;
            expected_command_last = 0;
        end else begin
            cycle <= cycle + 1;
            if (int'(dut.u_axi_read_burst_ctrl.outstanding_count_q) !== expected_outstanding)
                $fatal(1, "Outstanding counter mismatch");
            if (dut.read_cmd_last !== expected_command_last)
                $fatal(1, "Incorrect command-last pulse");
            expected_command_last = 0;
            case ({dut.read_burst_fire, (rvalid && rready && rlast)})
                2'b10: expected_outstanding = expected_outstanding + 1;
                2'b01: expected_outstanding = expected_outstanding - 1;
                2'b11: simultaneous_updates = simultaneous_updates + 1;
                default: ;
            endcase
            if (request_stalled && (!arvalid || araddr !== held_araddr || arlen !== held_arlen))
                $fatal(1, "AR request changed under backpressure");
            request_stalled <= arvalid && !arready;
            if (arvalid && !arready) begin
                held_araddr <= araddr;
                held_arlen <= arlen;
            end
            if (burst_stalled && (!dut.read_burst_valid || dut.issue_line !== held_burstline ||
                dut.issue_burst_blocks !== held_burstblocks || dut.issue_request_last !== held_burstlast))
                $fatal(1, "Burst request changed while outstanding metadata was full");
            burst_stalled <= dut.read_burst_valid && dut.read_req_busy;
            if (dut.read_burst_valid && dut.read_req_busy) begin
                held_burstline <= dut.issue_line;
                held_burstblocks <= dut.issue_burst_blocks;
                held_burstlast <= dut.issue_request_last;
            end
            if (dut.read_burst_fire) begin
                if (request_count >= expected_requests) $fatal(1, "Extra internal burst request");
                expected_address = case_base + 32'(request_rows[request_count]) * case_stride +
                    32'(request_offsets[request_count] * 64);
                if ({dut.issue_line, 6'b0} !== expected_address ||
                    dut.issue_burst_blocks != request_lengths[request_count] ||
                    dut.issue_request_last != (request_count == expected_requests - 1))
                    $fatal(1, "Wrong burst address/length/command-last at %0d", request_count);
                request_count = request_count + 1;
            end
            if (arvalid && arready) begin
                if (expect_row >= case_rows) $fatal(1, "Extra AXI request");
                expected_address = case_base + 32'(expect_row) * case_stride + 32'(expect_offset * 64);
                available = case_blocks - expect_offset;
                page_beats = (4096 - int'(expected_address[11:0])) / 64;
                beats = available < page_beats ? available : page_beats;
                if (araddr !== expected_address || int'(arlen) + 1 != beats || arsize != 6 || arburst != 1)
                    $fatal(1, "AXI request mismatch row=%0d offset=%0d addr=%h len=%0d",
                        expect_row, expect_offset, araddr, arlen);
                if (araddr[5:0] != 0 || int'(araddr[11:0]) + (int'(arlen) + 1) * 64 > 4096)
                    $fatal(1, "Unaligned or 4KB-crossing burst");
                burst_addresses[tail] <= araddr;
                burst_beats[tail] <= beats;
                tail <= tail + 1;
                expect_offset = expect_offset + beats;
                if (expect_offset == case_blocks) begin
                    expect_row = expect_row + 1;
                    expect_offset = 0;
                end
            end
            if (tail - head > peak_outstanding) peak_outstanding = tail - head;
            if (tail - head > OUTSTANDING_DEPTH) $fatal(1, "Outstanding capacity exceeded");
            if (rvalid && rready) begin
                response_count = response_count + 1;
                expected_command_last = rlast && response_count == case_rows * case_blocks;
                if (rlast) begin
                    head <= head + 1;
                    response_beat <= 0;
                end else response_beat <= response_beat + 1;
            end
            if (write_stalled && (!write_valid || write_addr !== held_writeaddr || write_data !== held_writedata))
                $fatal(1, "DTCM data/address changed under backpressure");
            write_stalled <= write_valid && !write_ready;
            if (write_valid && !write_ready) begin
                held_writeaddr <= write_addr;
                held_writedata <= write_data;
            end
            if (write_valid && write_ready) begin
                row_id = write_count / case_blocks;
                block_id = write_count % case_blocks;
                expected_address = case_base + 32'(row_id) * case_stride + 32'(block_id * 64);
                if (write_count >= case_rows * case_blocks ||
                    write_addr !== 15'(case_dtcm_base + row_id * case_dtcm_stride + block_id) ||
                    write_data !== {16{expected_address}})
                    $fatal(1, "DTCM write mismatch at block %0d", write_count);
                write_count = write_count + 1;
            end
            if (done_valid && (done_fault || write_count != case_rows * case_blocks ||
                response_count != case_rows * case_blocks || expect_row != case_rows ||
                request_count != expected_requests || head != tail))
                $fatal(1, "Premature/incorrect completion");
        end
    end

    task automatic run_case(input logic [31:0] base, stride, input integer nrows, nblocks,
                            input integer destination_stride);
        integer offset, remaining, page_remaining, count;
        logic [31:0] addr;
        begin
            @(negedge clk);
            if (!load_ready || head != tail) $fatal(1, "Previous command not complete");
            case_base = base;
            case_stride = stride;
            case_rows = nrows;
            case_blocks = nblocks;
            case_dtcm_base = 15'h400;
            case_dtcm_stride = destination_stride;
            expected_requests = 0;
            // 独立参考模型按字节地址枚举每行的合法 AXI burst。
            for (integer row_id = 0; row_id < nrows; row_id++) begin
                offset = 0;
                while (offset < nblocks) begin
                    addr = base + 32'(row_id) * stride + 32'(offset * 64);
                    remaining = nblocks - offset;
                    page_remaining = (4096 - int'(addr[11:0])) / 64;
                    count = remaining < page_remaining ? remaining : page_remaining;
                    request_rows[expected_requests] = row_id;
                    request_offsets[expected_requests] = offset;
                    request_lengths[expected_requests] = count;
                    expected_requests = expected_requests + 1;
                    offset = offset + count;
                end
            end
            expect_row = 0;
            expect_offset = 0;
            request_count = 0;
            response_count = 0;
            write_count = 0;
            peak_outstanding = 0;
            release_cycle = cycle + 40;
            ddr_line = base[31:6];
            ddr_stride_lines = stride[31:6];
            rows = 10'(nrows);
            blocks = 8'(nblocks);
            dtcm_line = case_dtcm_base;
            stride_lines = 10'(destination_stride);
            load_valid = 1;
            @(posedge clk);
            @(negedge clk);
            load_valid = 0;
            ddr_line = '1;
            ddr_stride_lines = '1;
            rows = '1;
            blocks = '1;
            dtcm_line = '1;
            stride_lines = '1;
            wait (cycle >= release_cycle - 2);
            @(negedge clk);
            if (response_count != 0 || load_ready || done_valid)
                $fatal(1, "Engine failed to wait for read returns");
            if (tail - head != (expected_requests < OUTSTANDING_DEPTH ? expected_requests : OUTSTANDING_DEPTH))
                $fatal(1, "Engine did not fill the same-command outstanding window");
            wait (done_valid);
            repeat (4) @(negedge clk);
            if (load_ready || !done_valid) $fatal(1, "Completion backpressure failed");
            done_ready = 1;
            @(posedge clk);
            @(negedge clk);
            done_ready = 0;
            if (!load_ready || done_valid) $fatal(1, "Engine did not release command");
            $display("PASS case: base=%h stride=%h rows=%0d blocks=%0d requests=%0d peak=%0d",
                base, stride, nrows, nblocks, expected_requests, peak_outstanding);
        end
    endtask

    initial begin
        repeat (3) @(negedge clk);
        rst_n = 1;
        run_case(32'h00000000, 32'd64, 1, 1, 1);
        run_case(32'hffffffc0, 32'd0, 1, 1, 1);
        run_case(32'h00000000, 32'hffffffc0, 2, 1, 1);
        run_case(32'h81234040, 32'd4096, 1, 63, 63);
        run_case(32'h80000fc0, 32'd256, 2, 4, 8);
        run_case(32'h81234000, 32'd4096, 1, 64, 64);
        run_case(32'h81234fc0, 32'h10000, 2, 255, 256);
        run_case(32'h81234000, 32'd64, 1023, 1, 1);
        run_case(32'h81234fc0, 32'd0, 3, 2, 4);
        run_case(32'h81234000, 32'd128, 3, 4, 8);
        run_case(32'h81234000, 32'd192, 3, 3, 4);
        if (OUTSTANDING_DEPTH > 1 && simultaneous_updates == 0)
            $fatal(1, "Simultaneous request/response counter update was not exercised");
        $display("PASS: block-based requests, 4KB boundaries, snapshots, outstanding and repeated commands");
        $finish;
    end

    initial begin
        #2000000;
        $fatal(1, "Timeout");
    end
endmodule

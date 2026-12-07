`timescale 1ns/1ps

// TMA 顶层数据往返：DDR -> DTCM -> DDR -> DTCM，命令共享队列和完成出口。
module tma_top_tb #(
    parameter integer CMD_QUEUE_DEPTH = 3,
    parameter integer ROB_AGE_W = 7,
    parameter logic [20:0] DTCM_BASE = 21'h10000
);
    localparam integer COMMANDS = 8;
    localparam logic [14:0] BASE_LINE = DTCM_BASE[20:6];
    logic clk = 0;
    always #5 clk = !clk;
    logic rst_n = 0;
    logic tma_valid = 0, tma_ready, tma_direction;
    logic [ROB_AGE_W-1:0] tma_age;
    logic [14:0] tma_line, tma_descriptor;
    logic [9:0] tma_stride;
    logic dtcm_valid, dtcm_ready, dtcm_write;
    logic [14:0] dtcm_addr;
    logic [511:0] dtcm_wdata, dtcm_rdata = 0;
    logic dtcm_rvalid = 0;
    logic done_valid, done_ready, busy;
    logic [ROB_AGE_W-1:0] done_age;
    logic arvalid, arready, arid, rvalid, rready, rlast;
    logic [31:0] araddr;
    logic [7:0] arlen;
    logic [2:0] arsize;
    logic [1:0] arburst, rresp;
    logic [511:0] rdata;
    logic awvalid, awready, awid, wvalid, wready, wlast, bready;
    logic [31:0] awaddr;
    logic [7:0] awlen;
    logic [2:0] awsize;
    logic [1:0] awburst;
    logic [511:0] wdata;
    logic [63:0] wstrb;
    logic bvalid = 0;
    logic [1:0] bresp = 0;
    logic [511:0] dtcm [0:17407];
    logic [511:0] ddr [0:65535];
    integer cycle = 0, accepted = 0, started = 0, completed = 0;
    integer completion_wait = 0, max_store_outstanding = 0;
    logic saw_queue_backpressure = 0;
    integer descriptor_reads [0:COMMANDS-1];
    integer reads [0:COMMANDS-1], writes [0:COMMANDS-1];
    integer returns [0:COMMANDS-1], b_returns [0:COMMANDS-1];
    integer ar_rows [0:COMMANDS-1], ar_blocks [0:COMMANDS-1];
    integer aw_rows [0:COMMANDS-1], aw_blocks [0:COMMANDS-1];
    logic [31:0] read_addr_queue [0:127], write_addr_queue [0:127];
    integer read_beats_queue [0:127], write_beats_queue [0:127];
    integer read_command_queue [0:127], write_command_queue [0:127];
    integer read_head = 0, read_tail = 0, read_beat = 0;
    integer write_head = 0, write_tail = 0, write_beat = 0, b_head = 0;
    logic dtcm_stalled = 0, held_write;
    logic [14:0] held_addr;
    logic [511:0] held_data;
    logic aw_stalled = 0, w_stalled = 0, completion_stalled = 0;
    logic [31:0] held_awaddr;
    logic [7:0] held_awlen;
    logic [511:0] held_wdata;
    logic held_wlast;
    logic [ROB_AGE_W-1:0] held_age;

    function automatic logic is_load(input integer id);
        is_load = id != 1 && id != 3 && id != 5;
    endfunction
    function automatic [31:0] ddr_base(input integer id);
        case (id)
            0, 6: ddr_base = 32'h80000fc0;
            1, 2: ddr_base = 32'h80100fc0;
            3, 4: ddr_base = 32'h80200fc0;
            default: ddr_base = 32'h80300040;
        endcase
    endfunction
    function automatic [31:0] ddr_stride(input integer id);
        case (id)
            1, 2: ddr_stride = 32'h3000;
            3, 4: ddr_stride = 32'h4000;
            default: ddr_stride = 32'h2000;
        endcase
    endfunction
    function automatic integer data_line(input integer id);
        case (id)
            0, 1: data_line = 'h100;
            2, 3: data_line = 'h500;
            4, 5: data_line = 'h900;
            6: data_line = 'hd00;
            default: data_line = 'h1100;
        endcase
    endfunction
    function automatic integer dtcm_stride(input integer id);
        case (id)
            0, 1, 6: dtcm_stride = 128;
            2, 3: dtcm_stride = 192;
            4, 5: dtcm_stride = 256;
            default: dtcm_stride = 320;
        endcase
    endfunction
    function automatic [ROB_AGE_W-1:0] age(input integer id);
        age = ROB_AGE_W'(125 + id * 29);
    endfunction
    function automatic [511:0] initial_data(input logic [31:0] address);
        for (integer i = 0; i < 16; i++)
            initial_data[i*32 +: 32] = (address + 32'(i * 4)) ^ 32'h5a396bc7;
    endfunction
    function automatic [511:0] expected_data(input integer index);
        expected_data = initial_data(32'h80000fc0 + 32'((index / 65) * 'h2000 +
            (index % 65) * 64));
    endfunction

    TMA #(.CMD_QUEUE_DEPTH(CMD_QUEUE_DEPTH), .ROB_AGE_W(ROB_AGE_W),
          .DTCM_BASE(DTCM_BASE)) dut (
        .clk(clk), .rst_n(rst_n), .tma_valid_i(tma_valid), .tma_ready_o(tma_ready),
        .tma_rob_age_i(tma_age), .tma_ddr_to_dtcm_i(tma_direction),
        .tma_dtcm_line_i(tma_line), .tma_descriptor_line_i(tma_descriptor),
        .tma_stride_lines_i(tma_stride), .tma_rows_i(10'd2), .tma_row_blocks_i(8'd65),
        .dtcm_valid_o(dtcm_valid), .dtcm_ready_i(dtcm_ready), .dtcm_write_o(dtcm_write),
        .dtcm_addr_o(dtcm_addr), .dtcm_wdata_o(dtcm_wdata),
        .dtcm_rvalid_i(dtcm_rvalid), .dtcm_rdata_i(dtcm_rdata), .busy_o(busy),
        .done_valid_o(done_valid), .done_ready_i(done_ready),
        .done_rob_age_o(done_age),
        .m_axi_arvalid_o(arvalid), .m_axi_arready_i(arready), .m_axi_arid_o(arid),
        .m_axi_araddr_o(araddr), .m_axi_arlen_o(arlen),
        .m_axi_arsize_o(arsize), .m_axi_arburst_o(arburst),
        .m_axi_rvalid_i(rvalid), .m_axi_rready_o(rready), .m_axi_rid_i(1'b0),
        .m_axi_rdata_i(rdata), .m_axi_rresp_i(rresp), .m_axi_rlast_i(rlast),
        .m_axi_awvalid_o(awvalid), .m_axi_awready_i(awready), .m_axi_awid_o(awid),
        .m_axi_awaddr_o(awaddr), .m_axi_awlen_o(awlen),
        .m_axi_awsize_o(awsize), .m_axi_awburst_o(awburst),
        .m_axi_wvalid_o(wvalid), .m_axi_wready_i(wready), .m_axi_wdata_o(wdata),
        .m_axi_wstrb_o(wstrb), .m_axi_wlast_o(wlast),
        .m_axi_bvalid_i(bvalid), .m_axi_bready_o(bready),
        .m_axi_bid_i(1'b0), .m_axi_bresp_i(bresp)
    );

    assign arready = cycle % 5 >= 2;
    assign awready = cycle % 7 >= 3;
    assign wready = cycle % 113 >= 80;
    assign rvalid = read_head < read_tail;
    assign rlast = read_beat + 1 == read_beats_queue[read_head];
    assign rdata = rvalid ? ddr[(read_addr_queue[read_head] - 32'h80000000) / 64 + read_beat] : '0;
    assign rresp = rvalid && read_command_queue[read_head] == 6 && returns[6] == 1 ? 2'b10 : 2'b00;
    // 首命令阻塞一段时间，确保后续方向不同的命令真正排进同一个 FIFO。
    assign dtcm_ready = cycle > 40 && cycle % 11 >= 4;
    assign done_ready = completion_wait >= 12;

    // B 通道独立延迟，并保持 valid/resp 到握手。
    always @(posedge clk) begin
        if (!rst_n) begin
            bvalid <= 0;
            bresp <= 0;
        end else if (bvalid && bready) begin
            bvalid <= 0;
        end else if (!bvalid && b_head < write_head && cycle % 17 >= 8) begin
            bvalid <= 1;
            bresp <= write_command_queue[b_head] == 3 && b_returns[3] == 1 ? 2'b10 : 2'b00;
        end
    end

    always @(posedge clk) begin : monitor
        integer id, row_id, block_id, remaining, page_blocks, expected_beats;
        logic [31:0] expected_addr;
        if (!rst_n) begin
            dtcm_rvalid <= 0;
            for (integer i = 0; i < COMMANDS; i++) begin
                descriptor_reads[i] = 0;
                reads[i] = 0;
                writes[i] = 0;
                returns[i] = 0;
                b_returns[i] = 0;
                ar_rows[i] = 0;
                ar_blocks[i] = 0;
                aw_rows[i] = 0;
                aw_blocks[i] = 0;
            end
        end else begin
            cycle <= cycle + 1;
            if (cycle > 30000) $fatal(1, "Timeout command=%0d", completed);
            if (tma_valid && !tma_ready) saw_queue_backpressure <= 1;
            if (tma_valid && tma_ready) accepted = accepted + 1;
            if (dut.cmd_start) begin
                if (started != completed) $fatal(1, "Overlapping active commands");
                started = started + 1;
            end
            if (dut.u_store.axi_outstanding_q > max_store_outstanding)
                max_store_outstanding <= dut.u_store.axi_outstanding_q;
            if (completed < COMMANDS && (is_load(completed) ? (awvalid || wvalid || bready) : arvalid))
                $fatal(1, "AXI activity from the wrong execution direction");

            if (dtcm_stalled && (!dtcm_valid || dtcm_write !== held_write ||
                dtcm_addr !== held_addr || dtcm_wdata !== held_data))
                $fatal(1, "DTCM request changed under backpressure");
            dtcm_stalled <= dtcm_valid && !dtcm_ready;
            held_write <= dtcm_write;
            held_addr <= dtcm_addr;
            held_data <= dtcm_wdata;
            // 描述符和 Store 源数据均通过同一个一拍同步读端口返回。
            dtcm_rvalid <= dtcm_valid && dtcm_ready && !dtcm_write;
            if (dtcm_valid && dtcm_ready) begin
                id = completed;
                if (id >= COMMANDS || started != completed + 1 || dtcm_addr >= 17408)
                    $fatal(1, "DTCM access without valid active context");
                if (!dtcm_write && dtcm_addr == 15'('h4000 + id)) begin
                    descriptor_reads[id] = descriptor_reads[id] + 1;
                    if (descriptor_reads[id] != 1 || dtcm_wdata != 0)
                        $fatal(1, "Duplicate or malformed descriptor request");
                    dtcm_rdata <= dtcm[dtcm_addr];
                end else begin
                    if (descriptor_reads[id] != 1 || dtcm_write !== is_load(id))
                        $fatal(1, "Data request before descriptor or in wrong direction");
                    block_id = dtcm_write ? writes[id] : reads[id];
                    if (block_id >= 130 || dtcm_addr !==
                        15'(data_line(id) + (block_id / 65) * dtcm_stride(id) + block_id % 65))
                        $fatal(1, "DTCM data address mismatch command=%0d block=%0d", id, block_id);
                    if (dtcm_write) begin
                        if (dtcm_wdata !== expected_data(block_id))
                            $fatal(1, "DTCM data mismatch command=%0d block=%0d", id, block_id);
                        dtcm[dtcm_addr] <= dtcm_wdata;
                        writes[id] = writes[id] + 1;
                    end else begin
                        if (dtcm_wdata != 0) $fatal(1, "Nonzero write data on Store read");
                        dtcm_rdata <= dtcm[dtcm_addr];
                        reads[id] = reads[id] + 1;
                    end
                end
            end

            if (arvalid && arready) begin
                id = completed;
                expected_addr = ddr_base(id) + 32'(ar_rows[id]) * ddr_stride(id) + 32'(ar_blocks[id] * 64);
                remaining = 65 - ar_blocks[id];
                page_blocks = (4096 - int'(expected_addr[11:0])) / 64;
                expected_beats = remaining < page_blocks ? remaining : page_blocks;
                if (!is_load(id) || descriptor_reads[id] != 1 || ar_rows[id] >= 2 ||
                    araddr !== expected_addr || int'(arlen) + 1 != expected_beats ||
                    arsize !== 6 || arburst !== 1 || arid !== 0)
                    $fatal(1, "Incorrect AR burst command=%0d", id);
                read_addr_queue[read_tail] <= araddr;
                read_beats_queue[read_tail] <= expected_beats;
                read_command_queue[read_tail] <= id;
                read_tail <= read_tail + 1;
                ar_blocks[id] = ar_blocks[id] + expected_beats;
                if (ar_blocks[id] == 65) begin
                    ar_blocks[id] = 0;
                    ar_rows[id] = ar_rows[id] + 1;
                end
            end
            if (rvalid && rready) begin
                returns[read_command_queue[read_head]] <= returns[read_command_queue[read_head]] + 1;
                if (rlast) begin
                    read_head <= read_head + 1;
                    read_beat <= 0;
                end else read_beat <= read_beat + 1;
            end

            if (aw_stalled && (!awvalid || awaddr !== held_awaddr || awlen !== held_awlen))
                $fatal(1, "AW changed under backpressure");
            aw_stalled <= awvalid && !awready;
            held_awaddr <= awaddr;
            held_awlen <= awlen;
            if (awvalid && awready) begin
                id = completed;
                expected_addr = ddr_base(id) + 32'(aw_rows[id]) * ddr_stride(id) + 32'(aw_blocks[id] * 64);
                remaining = 65 - aw_blocks[id];
                page_blocks = (4096 - int'(expected_addr[11:0])) / 64;
                expected_beats = remaining < page_blocks ? remaining : page_blocks;
                if (is_load(id) || descriptor_reads[id] != 1 || aw_rows[id] >= 2 ||
                    awaddr !== expected_addr || int'(awlen) + 1 != expected_beats ||
                    awsize !== 6 || awburst !== 1 || awid !== 0)
                    $fatal(1, "Incorrect AW burst command=%0d", id);
                write_addr_queue[write_tail] <= awaddr;
                write_beats_queue[write_tail] <= expected_beats;
                write_command_queue[write_tail] <= id;
                write_tail <= write_tail + 1;
                aw_blocks[id] = aw_blocks[id] + expected_beats;
                if (aw_blocks[id] == 65) begin
                    aw_blocks[id] = 0;
                    aw_rows[id] = aw_rows[id] + 1;
                end
            end
            if (w_stalled && (!wvalid || wdata !== held_wdata || wlast !== held_wlast ||
                wstrb !== 64'hffff_ffff_ffff_ffff))
                $fatal(1, "W changed under backpressure");
            w_stalled <= wvalid && !wready;
            held_wdata <= wdata;
            held_wlast <= wlast;
            if (wvalid && wready) begin
                id = completed;
                if (write_head >= write_tail || write_command_queue[write_head] != id ||
                    is_load(id) || wdata !== expected_data(writes[id]) ||
                    wstrb !== 64'hffff_ffff_ffff_ffff ||
                    wlast !== (write_beat + 1 == write_beats_queue[write_head]))
                    $fatal(1, "Incorrect W data/context command=%0d block=%0d", id, writes[id]);
                ddr[(write_addr_queue[write_head] - 32'h80000000) / 64 + write_beat] <= wdata;
                writes[id] = writes[id] + 1;
                if (wlast) begin
                    write_head <= write_head + 1;
                    write_beat <= 0;
                end else write_beat <= write_beat + 1;
            end
            if (bvalid && bready) begin
                if (b_head >= write_head || write_command_queue[b_head] != completed)
                    $fatal(1, "B without matching completed W burst");
                b_returns[completed] <= b_returns[completed] + 1;
                b_head <= b_head + 1;
            end

            if (completion_stalled && (!done_valid || done_age !== held_age))
                $fatal(1, "Completion changed under backpressure");
            completion_stalled <= done_valid && !done_ready;
            if (done_valid) begin
                id = completed;
                if (done_age !== age(id) ||
                    descriptor_reads[id] != 1 ||
                    !busy || dtcm_valid || arvalid || awvalid || wvalid || bready ||
                    started != completed + 1 || read_head != read_tail ||
                    write_head != write_tail || b_head != write_tail)
                    $fatal(1, "Incorrect completion/context command=%0d", id);
                if (is_load(id)) begin
                    if (returns[id] != 130 || ar_rows[id] != 2 ||
                        writes[id] != 130)
                        $fatal(1, "Load not drained command=%0d", id);
                end else if (reads[id] != 130 || writes[id] != 130 || aw_rows[id] != 2 || b_returns[id] != 4)
                    $fatal(1, "Store not drained command=%0d", id);
                held_age <= done_age;
                completion_wait <= completion_wait + 1;
                if (done_ready) begin
                    $display("PASS mixed command=%0d load=%b age=%h data_blocks=%0d",
                        id, is_load(id), done_age, writes[id]);
                    completed = completed + 1;
                end
            end else completion_wait <= 0;
        end
    end

    initial begin
        for (integer i = 0; i < 17408; i++) dtcm[i] = {16{32'hdeadbeef}};
        for (integer i = 0; i < 65536; i++) ddr[i] = initial_data(32'h80000000 + 32'(i * 64));
        for (integer id = 0; id < COMMANDS; id++)
            dtcm['h4000 + id] = {448'hfeed0123, (ddr_stride(id) >> 6), (ddr_base(id) >> 6)};
        repeat (3) @(negedge clk);
        rst_n = 1;
        for (integer id = 0; id < COMMANDS; id++) begin
            @(negedge clk);
            tma_age = age(id);
            tma_direction = is_load(id);
            tma_line = BASE_LINE + 15'(data_line(id));
            tma_descriptor = BASE_LINE + 15'('h4000 + id);
            tma_stride = 10'(dtcm_stride(id));
            tma_valid = 1;
            do @(posedge clk); while (!tma_ready);
            @(negedge clk);
            tma_valid = 0;
            {tma_age, tma_direction, tma_line, tma_descriptor, tma_stride} = '1;
        end
        wait (completed == COMMANDS);
        repeat (4) @(negedge clk);
        if (busy || done_valid || dtcm_valid || arvalid || awvalid || wvalid || bready ||
            !tma_ready || accepted != COMMANDS || max_store_outstanding != 4 ||
            !saw_queue_backpressure)
            $fatal(1, "Final idle/queue/outstanding coverage mismatch");
        // 两行之间的 stride 空洞不能被误写。
        for (integer id = 0; id < COMMANDS; id++) begin
            if (is_load(id)) begin
                for (integer gap = 65; gap < dtcm_stride(id); gap++)
                    if (dtcm[data_line(id) + gap] !== {16{32'hdeadbeef}})
                        $fatal(1, "DTCM row padding overwritten command=%0d", id);
            end
        end
        $display("PASS: queued mixed Load/Store, DDR data round trip, descriptors, ignored RRESP/BRESP, ROB and backpressure");
        $finish;
    end
endmodule

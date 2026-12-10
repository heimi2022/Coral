// 独立验证 TMAStore，不接入 TMA 顶层。
module tma_store_stress_tb #(
    parameter int ROWS = 3,
    parameter int ROW_BLOCKS = 255,
    parameter int DDR_LINE = 63,
    parameter int DTCM_LINE = 1024,
    parameter int DDR_STRIDE = 320,
    parameter int DTCM_STRIDE = 256,
    parameter int STALL_MODE = 1,
    parameter bit HOLD_B = 1'b0,
    parameter bit PAUSE_AW = 1'b0,
    parameter bit ALIGN_AW_B = 1'b0,
    parameter bit CHECK_W_CONTINUOUS = 1'b0,
    // 测试响应码不影响搬运；-1 为全 OKAY，其它值指定第一条命令的 SLVERR 序号。
    parameter int FAULT_INDEX = -1
);
    logic clk = 1'b0;
    logic rst_n = 1'b0;
    always #5 clk = ~clk;

    logic store_valid = 1'b0;
    wire store_ready;
    wire read_valid;
    logic read_ready = 1'b0;
    wire [14:0] read_addr;
    logic rvalid = 1'b0;
    logic [511:0] rdata = '0;
    wire done_valid;
    logic done_ready = 1'b0;
    wire awvalid, awid;
    logic awready = 1'b0;
    wire [31:0] awaddr;
    wire [7:0] awlen;
    wire [2:0] awsize;
    wire [1:0] awburst;
    wire wvalid, wlast;
    logic wready = 1'b0;
    wire [511:0] wdata;
    wire [63:0] wstrb;
    logic bvalid = 1'b0;
    wire bready;
    logic [1:0] bresp = '0;

    integer cycle = 0;
    integer round = 0;
    integer aw_count = 0;
    integer w_count = 0;
    integer read_count = 0;
    integer w_burst_count = 0;
    integer b_count = 0;
    integer w_in_burst = 0;
    integer max_outstanding = 0;
    integer overlap_count = 0;
    integer first_b_cycle = -1;
    integer expected_bursts = 0;
    integer expected_addr [0:8191];
    integer expected_beats [0:8191];
    integer row_idx, offset, line_idx, beats;
    bit saw_empty_before_last_aw = 1'b0;
    bit aw_stalled = 1'b0;
    bit w_stalled = 1'b0;
    bit read_stalled = 1'b0;
    bit b_stalled = 1'b0;
    logic [31:0] held_awaddr;
    logic [7:0] held_awlen;
    logic [511:0] held_wdata;
    logic held_wlast;
    logic [14:0] held_read_addr;
    logic [1:0] held_bresp;

    function automatic [14:0] expected_line(input integer index);
        expected_line = 15'(DTCM_LINE + (index / ROW_BLOCKS) * DTCM_STRIDE +
            index % ROW_BLOCKS);
    endfunction

    function automatic [511:0] line_data(input logic [14:0] line);
        integer word_idx;
        for (word_idx = 0; word_idx < 16; word_idx = word_idx + 1)
            line_data[word_idx*32 +: 32] = {1'b0, line, 16'(word_idx)} ^
                (32'h69a5_0000 + round * 32'h0101_0101);
    endfunction

    // 从逻辑行独立生成期望 burst，不使用 DUT 的拆分状态。
    initial begin
        for (row_idx = 0; row_idx < ROWS; row_idx = row_idx + 1) begin
            offset = 0;
            while (offset < ROW_BLOCKS) begin
                line_idx = DDR_LINE + row_idx * DDR_STRIDE + offset;
                beats = 64 - line_idx % 64;
                if (beats > ROW_BLOCKS - offset)
                    beats = ROW_BLOCKS - offset;
                expected_addr[expected_bursts] = line_idx * 64;
                expected_beats[expected_bursts] = beats;
                expected_bursts = expected_bursts + 1;
                offset = offset + beats;
            end
        end
    end

    // 用真实的一拍同步读模型，返回没有 ready。
    always @(posedge clk) begin
        if (!rst_n) begin
            rvalid <= 1'b0;
            rdata <= '0;
        end else begin
            rvalid <= read_valid && read_ready;
            if (read_valid && read_ready)
                rdata <= line_data(read_addr);
        end
    end

    always @(negedge clk) begin
        if (rst_n) begin
            awready = STALL_MODE == 0 || cycle % 7 != 0;
            read_ready = STALL_MODE == 0 || cycle % 5 < 3;
            wready = STALL_MODE == 0 ||
                (STALL_MODE == 1 ? cycle % 4 != 0 : cycle % 113 >= 80);
            // 第一笔 B 返回前后暂缓下一 AW，制造中途在途数归零。
            if (PAUSE_AW && aw_count == 1 &&
                (first_b_cycle < 0 || cycle < first_b_cycle + 20))
                awready = 1'b0;
            if (ALIGN_AW_B && aw_count == 1)
                awready = bvalid;
        end
    end

    // 一个 WLAST 对应一个 B；BVALID 一旦拉高就保持到握手。
    always @(posedge clk) begin
        if (!rst_n) begin
            bvalid <= 1'b0;
            bresp <= '0;
        end else if (bvalid && bready) begin
            bvalid <= 1'b0;
        end else if (!bvalid && w_burst_count > b_count &&
            (!HOLD_B || w_burst_count >= (expected_bursts < 4 ? expected_bursts : 4)) &&
            (STALL_MODE == 0 || cycle % 17 >= 5)) begin
            bvalid <= 1'b1;
            bresp <= round == 0 && b_count == FAULT_INDEX ? 2'b10 : 2'b00;
        end
    end

    always @(posedge clk) begin
        if (rst_n) begin
            cycle <= cycle + 1;
            if (cycle > 500000)
                $fatal(1, "timeout AW=%0d W=%0d B=%0d", aw_count, w_count, b_count);
            if (store_valid && store_ready) begin
                aw_count <= 0;
                w_count <= 0;
                read_count <= 0;
                w_burst_count <= 0;
                b_count <= 0;
                w_in_burst <= 0;
                first_b_cycle <= -1;
            end else begin
                if (read_valid && read_ready) begin
                    if (read_count >= ROWS * ROW_BLOCKS ||
                        read_addr !== expected_line(read_count))
                        $fatal(1, "DTCM address mismatch at block %0d", read_count);
                    read_count <= read_count + 1;
                end
                if (awvalid && awready) begin
                    if (aw_count >= expected_bursts || awaddr !== expected_addr[aw_count] ||
                        int'(awlen) + 1 != expected_beats[aw_count] || awid !== 1'b0 ||
                        awsize !== 3'd6 || awburst !== 2'b01)
                        $fatal(1, "AW mismatch at burst %0d", aw_count);
                    aw_count <= aw_count + 1;
                end
                if (wvalid && wready) begin
                    if (w_count >= ROWS * ROW_BLOCKS || w_burst_count >= aw_count ||
                        wdata !== line_data(expected_line(w_count)) ||
                        wstrb !== 64'hffff_ffff_ffff_ffff ||
                        wlast !== (w_in_burst + 1 == expected_beats[w_burst_count]))
                        $fatal(1, "W mismatch at block %0d, burst %0d", w_count, w_burst_count);
                    w_count <= w_count + 1;
                    if (wlast) begin
                        w_in_burst <= 0;
                        w_burst_count <= w_burst_count + 1;
                    end else begin
                        w_in_burst <= w_in_burst + 1;
                    end
                end
                if (bvalid && bready) begin
                    if (b_count >= w_burst_count)
                        $fatal(1, "B accepted before corresponding WLAST");
                    b_count <= b_count + 1;
                    if (b_count == 0)
                        first_b_cycle <= cycle;
                end
            end

            if (aw_count - b_count > max_outstanding)
                max_outstanding <= aw_count - b_count;
            if (aw_count - b_count > 4 || b_count > aw_count)
                $fatal(1, "outstanding count out of bounds");
            if (awvalid && awready && bvalid && bready)
                overlap_count <= overlap_count + 1;
            if (aw_count > 0 && aw_count < expected_bursts && aw_count == b_count)
                saw_empty_before_last_aw <= 1'b1;
            if (dut.axi_outstanding_q !== 3'(aw_count - b_count) ||
                dut.read_reserved_q !== 2'(read_count - w_count))
                $fatal(1, "reservation/outstanding scoreboard mismatch");
            if (dut.data_fifo_push && dut.data_fifo_full)
                $fatal(1, "DTCM return would overflow data FIFO");
            // 无背压单 burst：首块送出后，后续每拍都应完成一个 W 握手。
            if (CHECK_W_CONTINUOUS && w_count > 0 && w_count < ROWS * ROW_BLOCKS &&
                !(wvalid && wready))
                $fatal(1, "W stream bubble after block %0d", w_count);
            if (done_valid && (aw_count != expected_bursts || b_count != expected_bursts ||
                w_count != ROWS * ROW_BLOCKS || read_count != ROWS * ROW_BLOCKS))
                $fatal(1, "completion before all data and responses drained");

            if (aw_stalled && (!awvalid || awaddr !== held_awaddr || awlen !== held_awlen))
                $fatal(1, "AW changed under backpressure");
            if (w_stalled && (!wvalid || wdata !== held_wdata || wlast !== held_wlast ||
                wstrb !== 64'hffff_ffff_ffff_ffff))
                $fatal(1, "W changed under backpressure");
            if (read_stalled && (!read_valid || read_addr !== held_read_addr))
                $fatal(1, "DTCM read changed under backpressure");
            if (b_stalled && (!bvalid || bresp !== held_bresp))
                $fatal(1, "testbench B changed under backpressure");
            aw_stalled <= awvalid && !awready;
            held_awaddr <= awaddr;
            held_awlen <= awlen;
            w_stalled <= wvalid && !wready;
            held_wdata <= wdata;
            held_wlast <= wlast;
            read_stalled <= read_valid && !read_ready;
            held_read_addr <= read_addr;
            b_stalled <= bvalid && !bready;
            held_bresp <= bresp;
        end
    end

    // 不复位连续执行两条命令，检查完成握手和后续命令。
    initial begin
        repeat (3) @(negedge clk);
        rst_n = 1'b1;
        for (round = 0; round < 2; round = round + 1) begin
            @(negedge clk);
            store_valid = 1'b1;
            do @(posedge clk); while (!store_ready);
            @(negedge clk);
            store_valid = 1'b0;
            do @(negedge clk); while (!done_valid);
            repeat (7) begin
                if (!done_valid || store_ready)
                    $fatal(1, "completion/status not held correctly");
                @(negedge clk);
            end
            done_ready = 1'b1;
            @(negedge clk);
            done_ready = 1'b0;
            if (done_valid || !store_ready)
                $fatal(1, "command not released after completion handshake");
        end
        if (HOLD_B && expected_bursts >= 4 && max_outstanding != 4)
            $fatal(1, "did not exercise four outstanding bursts");
        if (PAUSE_AW && !saw_empty_before_last_aw)
            $fatal(1, "did not exercise zero outstanding before final AW");
        if (ALIGN_AW_B && overlap_count == 0)
            $fatal(1, "did not exercise simultaneous AW/B handshakes");
        $display("PASS rows=%0d blocks=%0d bursts/command=%0d fault=%0d stall=%0d max_out=%0d AW/B_overlap=%0d",
            ROWS, ROW_BLOCKS, expected_bursts, FAULT_INDEX, STALL_MODE,
            max_outstanding, overlap_count);
        $finish;
    end

    TMAStore dut (
        .clk(clk), .rst_n(rst_n),
        .store_valid_i(store_valid), .store_ready_o(store_ready),
        .store_ddr_line_i(26'(DDR_LINE)), .store_ddr_stride_lines_i(26'(DDR_STRIDE)),
        .store_dtcm_line_i(15'(DTCM_LINE)), .store_dtcm_stride_lines_i(10'(DTCM_STRIDE)),
        .store_rows_i(10'(ROWS)), .store_row_blocks_i(8'(ROW_BLOCKS)),
        .dtcm_read_valid_o(read_valid), .dtcm_read_ready_i(read_ready),
        .dtcm_read_addr_o(read_addr), .dtcm_rvalid_i(rvalid), .dtcm_rdata_i(rdata),
        .done_valid_o(done_valid), .done_ready_i(done_ready),
        .m_axi_awvalid_o(awvalid), .m_axi_awready_i(awready), .m_axi_awid_o(awid),
        .m_axi_awaddr_o(awaddr), .m_axi_awlen_o(awlen),
        .m_axi_awsize_o(awsize), .m_axi_awburst_o(awburst),
        .m_axi_wvalid_o(wvalid), .m_axi_wready_i(wready), .m_axi_wdata_o(wdata),
        .m_axi_wstrb_o(wstrb), .m_axi_wlast_o(wlast),
        .m_axi_bvalid_i(bvalid), .m_axi_bready_o(bready), .m_axi_bid_i(1'b0), .m_axi_bresp_i(bresp)
    );
endmodule

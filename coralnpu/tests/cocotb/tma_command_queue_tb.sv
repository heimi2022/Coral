`timescale 1ns/1ps

// 验证命令排队和描述符上下文；阻塞 DDR 请求，完整搬运由独立测试覆盖。
module tma_command_queue_tb #(
    parameter integer CMD_QUEUE_DEPTH = 8,
    parameter integer ROB_AGE_W = 7,
    parameter logic [20:0] DTCM_BASE = 21'h10000
);
    localparam integer CMD_W = ROB_AGE_W + 59;
    logic clk = 0;
    always #5 clk = !clk;
    logic rst_n = 0;
    logic tma_valid = 0, tma_ready;
    logic [ROB_AGE_W-1:0] tma_age = 0;
    logic tma_ddr_to_dtcm = 0;
    logic [14:0] tma_dtcm_line = 0;
    logic [14:0] tma_descriptor = 0;
    logic [9:0] tma_stride = 0, tma_rows = 0;
    logic [7:0] tma_blocks = 0;
    logic busy, done;
    logic arvalid, rready, awvalid, wvalid, bready;
    logic dtcm_valid, dtcm_write;
    logic dtcm_ready = 0, dtcm_rvalid = 0;
    logic [14:0] dtcm_addr;
    logic [511:0] dtcm_wdata;
    logic [511:0] dtcm_rdata = 0;
    logic [7:0] descriptor_bytes [0:255];
    logic [511:0] descriptor_data;
    string descriptor_file;
    wire [CMD_W-1:0] active_command = {
        dut.rob_age_q, dut.ddr_to_dtcm_q, dut.dtcm_line_q,
        dut.descriptor_line_q, dut.stride_lines_q, dut.rows_q, dut.row_blocks_q
    };
    integer accepted = 0, started = 0, reads = 0;

    TMA #(.ROB_AGE_W(ROB_AGE_W), .CMD_QUEUE_DEPTH(CMD_QUEUE_DEPTH),
        .DTCM_BASE(DTCM_BASE)) dut (
        .clk(clk), .rst_n(rst_n),
        .tma_valid_i(tma_valid), .tma_ready_o(tma_ready),
        .tma_rob_age_i(tma_age), .tma_ddr_to_dtcm_i(tma_ddr_to_dtcm),
        .tma_dtcm_line_i(tma_dtcm_line), .tma_descriptor_line_i(tma_descriptor),
        .tma_stride_lines_i(tma_stride), .tma_rows_i(tma_rows), .tma_row_blocks_i(tma_blocks),
        .busy_o(busy), .done_valid_o(done), .done_ready_i(1'b0),
        .dtcm_valid_o(dtcm_valid), .dtcm_ready_i(dtcm_ready), .dtcm_write_o(dtcm_write),
        .dtcm_addr_o(dtcm_addr), .dtcm_wdata_o(dtcm_wdata),
        .dtcm_rvalid_i(dtcm_rvalid), .dtcm_rdata_i(dtcm_rdata),
        .m_axi_arvalid_o(arvalid), .m_axi_arready_i(1'b0),
        .m_axi_rvalid_i(1'b0), .m_axi_rready_o(rready), .m_axi_rid_i(1'b0),
        .m_axi_rdata_i('0), .m_axi_rresp_i(2'b0), .m_axi_rlast_i(1'b1),
        .m_axi_awvalid_o(awvalid), .m_axi_awready_i(1'b0),
        .m_axi_wvalid_o(wvalid), .m_axi_wready_i(1'b1),
        .m_axi_bvalid_i(1'b0), .m_axi_bready_o(bready),
        .m_axi_bid_i(1'b0), .m_axi_bresp_i(2'b0)
    );

    function automatic [CMD_W-1:0] command_pattern(input integer idx);
        logic [ROB_AGE_W-1:0] age;
        logic direction;
        logic [20:0] address;
        logic [14:0] descriptor;
        logic [9:0] stride, rows;
        logic [7:0] blocks;
        begin
            age = ROB_AGE_W'(idx * 29 + 63);
            direction = idx % 2 == 0;
            case (idx % 4)
                0: begin
                    address = 21'h1fffc0; descriptor = 15'h7fff;
                    stride = 10'h3ff; rows = 10'h3ff; blocks = 8'hff;
                end
                1: begin
                    address = 21'(DTCM_BASE + 21'h80);
                    descriptor = 15'((DTCM_BASE >> 6) + 15'h4001);
                    stride = 10'd8; rows = 10'd128; blocks = 8'd4;
                end
                2: begin
                    address = 21'(DTCM_BASE + 21'hf0000);
                    descriptor = 15'((DTCM_BASE >> 6) + 15'h43ff);
                    stride = 10'd512; rows = 10'd512; blocks = 8'd128;
                end
                default: begin
                    address = DTCM_BASE; descriptor = DTCM_BASE[20:6];
                    stride = 1; rows = 1; blocks = 1;
                end
            endcase
            command_pattern = {age, direction, address[20:6], descriptor, stride, rows, blocks};
        end
    endfunction

    task automatic drive_command(input logic [CMD_W-1:0] command);
        {tma_age, tma_ddr_to_dtcm, tma_dtcm_line, tma_descriptor,
            tma_stride, tma_rows, tma_blocks} = command;
    endtask

    always @(posedge clk) begin
        if (!rst_n) begin
            accepted <= 0;
            started <= 0;
            reads <= 0;
        end else begin
            if (tma_valid && tma_ready) accepted <= accepted + 1;
            if (dut.cmd_start) started <= started + 1;
            if (dtcm_valid && dtcm_ready) reads <= reads + 1;
            if (dtcm_valid && (dtcm_write || dtcm_wdata != 0))
                $fatal(1, "Descriptor request must be a read");
            if (done || wvalid || bready || (awvalid && dut.ddr_to_dtcm_q))
                $fatal(1, "Unexpected completion or DDR write request");
            if ((dut.state_q == dut.DESCRIPTOR_REQUEST || dut.state_q == dut.DESCRIPTOR_RESPONSE)
                && (arvalid || awvalid)) $fatal(1, "DDR request before descriptor response");
        end
    end

    initial begin
        if (!$value$plusargs("descriptors=%s", descriptor_file))
            $fatal(1, "Pass +descriptors=<C-generated hex file>");
        $readmemh(descriptor_file, descriptor_bytes);
        if ($bits(dut.cmd_fifo_data_in) != CMD_W) $fatal(1, "Command width mismatch");
        if ($bits(dut.dtcm_line_q) != 15) $fatal(1, "DTCM line width mismatch");
        if ($bits(dtcm_addr) != 15 || $bits(dtcm_wdata) != 512)
            $fatal(1, "DTCM interface width mismatch");
        for (integer phase = 0; phase < 4; phase++) begin
            @(negedge clk);
            rst_n = 0;
            tma_valid = 0;
            dtcm_ready = 0;
            dtcm_rvalid = 0;
            dtcm_rdata = 0;
            repeat (2) @(negedge clk);
            if (busy || dut.command_active_q) $fatal(1, "Reset did not clear pending commands");
            rst_n = 1;
            @(negedge clk);
            if (busy || !tma_ready) $fatal(1, "Expected an empty command queue");

            // 连续入队时，第二条入队与第一条进入当前命令寄存器可以同拍发生。
            for (integer i = 0; i <= CMD_QUEUE_DEPTH; i++) begin
                drive_command(command_pattern(phase + i));
                tma_valid = 1;
                // FIFO 满时不支持同拍出队旁路，保持命令直到 ready。
                do @(posedge clk); while (!tma_ready);
                #1;
                @(negedge clk);
            end
            tma_valid = 0;
            drive_command('0);
            repeat (3) @(negedge clk);
            if (tma_ready || !busy || started != 1 || accepted != CMD_QUEUE_DEPTH + 1)
                $fatal(1, "Expected one active command and a full queue");
            if (!dtcm_valid || reads != 0) $fatal(1, "Descriptor request missing under backpressure");
            if (active_command !== command_pattern(phase))
                $fatal(1, "Current command lost operand bits");
            case (phase)
                0: if (dtcm_addr !== 15'(15'h7fff - (DTCM_BASE >> 6)))
                    $fatal(1, "Top address conversion mismatch");
                1: if (dtcm_addr !== 15'h4001)
                    $fatal(1, "Scalar descriptor address conversion mismatch");
                2: if (dtcm_addr !== 15'h43ff)
                    $fatal(1, "Scalar region end conversion mismatch");
                3: if (dtcm_addr !== 15'd0)
                    $fatal(1, "DTCM base must map to row zero");
            endcase
            if (dut.cmd_fifo_data_out !== command_pattern(phase + 1))
                $fatal(1, "Queue head order mismatch");

            // 检查所有已接收 entry 的位宽和顺序；DDR 被阻塞，当前命令尚不能完成。
            for (integer i = 0; i < CMD_QUEUE_DEPTH; i++) begin
                if (dut.u_cmd_fifo.mem[(int'(dut.u_cmd_fifo.rd_addr) + i) % CMD_QUEUE_DEPTH]
                    !== command_pattern(phase + i + 1))
                    $fatal(1, "Queued command snapshot mismatch at entry %0d", i);
            end

            // 满队列时持续提交新数据，不能覆盖当前命令或队列中已有命令。
            tma_valid = 1;
            drive_command('1);
            // 未握手前的返回不能被错误地当成描述符。
            dtcm_rvalid = 1;
            dtcm_rdata = '1;
            repeat (5) @(negedge clk);
            if (tma_ready || accepted != CMD_QUEUE_DEPTH + 1 || started != 1 ||
                active_command !== command_pattern(phase) ||
                dut.cmd_fifo_data_out !== command_pattern(phase + 1))
                $fatal(1, "Backpressure failed to retain command snapshots");
            tma_valid = 0;
            if (!dtcm_valid || reads != 0 || dut.ddr_base_line_q != 0 || dut.ddr_stride_lines_q != 0)
                $fatal(1, "Request changed or unrequested response was captured");

            dtcm_rvalid = 0;
            dtcm_ready = 1;
            @(posedge clk);
            #1;
            if (dtcm_valid || reads != 1) $fatal(1, "Descriptor request was not consumed once");
            @(negedge clk);
            for (integer i = 0; i < 64; i++)
                descriptor_data[i*8 +: 8] = descriptor_bytes[phase*64 + i];
            // phase 3 额外延迟返回，检查等待期间也不会重复发请求。
            if (phase == 3) begin
                repeat (3) @(negedge clk);
                if (reads != 1 || dut.ddr_base_line_q != 0) $fatal(1, "Response wait failed");
            end
            dtcm_rdata = descriptor_data;
            dtcm_rvalid = 1;
            @(posedge clk);
            #1;
            if (dut.ddr_base_line_q !== descriptor_data[25:0] ||
                dut.ddr_stride_lines_q !== descriptor_data[57:32] ||
                dut.state_q != dut.DESCRIPTOR_READY)
                $fatal(1, "Descriptor data was not captured correctly");
            @(negedge clk);
            // READY 期间的输入变化不能覆盖已锁存的 DDR 参数。
            dtcm_rvalid = 0;
            dtcm_rdata = ~descriptor_data;
            repeat (5) @(negedge clk);
            if (dut.ddr_base_line_q !== descriptor_data[25:0] ||
                dut.ddr_stride_lines_q !== descriptor_data[57:32] ||
                reads != 1 || started != 1 || !busy || dtcm_valid || done ||
                active_command !== command_pattern(phase))
                $fatal(1, "Descriptor context changed or command completed prematurely");
        end

        // 在请求背压、等待读返回两个阶段分别复位，旧请求/上下文必须清除。
        for (integer abort_stage = 0; abort_stage < 2; abort_stage++) begin
            @(negedge clk);
            rst_n = 0;
            tma_valid = 0;
            dtcm_ready = 0;
            dtcm_rvalid = 0;
            repeat (2) @(negedge clk);
            rst_n = 1;
            drive_command(command_pattern(abort_stage));
            tma_valid = 1;
            @(posedge clk);
            @(negedge clk);
            tma_valid = 0;
            repeat (2) @(negedge clk);
            if (!dtcm_valid) $fatal(1, "Abort test did not reach request state");
            if (abort_stage == 1) begin
                dtcm_ready = 1;
                @(posedge clk);
                @(negedge clk);
                if (dtcm_valid || reads != 1) $fatal(1, "Abort test did not reach response state");
            end
            rst_n = 0;
            repeat (2) @(negedge clk);
            if (dtcm_valid || busy || dut.ddr_base_line_q != 0 || dut.ddr_stride_lines_q != 0)
                $fatal(1, "Reset did not abort descriptor fetch");
        end
        @(negedge clk);
        rst_n = 0;
        repeat (2) @(negedge clk);
        rst_n = 1;
        repeat (3) @(negedge clk);
        if (busy || dtcm_valid || !tma_ready || started != 0 || accepted != 0)
            $fatal(1, "Reset leaked an old command");
        $display("PASS: TMA descriptor fetch, C-generated data, backpressure, snapshots and reset");
        $finish;
    end

    initial begin
        #100000;
        $fatal(1, "Timeout");
    end
endmodule

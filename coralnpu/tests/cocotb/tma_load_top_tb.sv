`timescale 1ns/1ps

module tma_load_top_tb #(
    parameter integer CMD_QUEUE_DEPTH = 3,
    parameter integer ROB_AGE_W = 7,
    parameter logic [20:0] DTCM_BASE = 21'h10000
);
    localparam integer COMMANDS = 6;
    localparam logic [14:0] BASE_LINE = DTCM_BASE[20:6];
    logic clk = 0;
    always #5 clk = !clk;
    logic rst_n = 0;
    logic tma_valid = 0, tma_ready;
    logic [ROB_AGE_W-1:0] tma_age;
    logic [14:0] tma_line, tma_descriptor;
    logic [9:0] tma_stride, tma_rows;
    logic [7:0] tma_blocks;
    logic dtcm_valid, dtcm_ready, dtcm_write;
    logic [14:0] dtcm_addr;
    logic [511:0] dtcm_wdata, dtcm_rdata = 0;
    logic dtcm_rvalid = 0;
    logic done_valid, done_ready, done_fault, done_illegal, busy;
    logic [ROB_AGE_W-1:0] done_age;
    logic [31:0] done_fault_addr;
    logic arvalid, arready, rvalid, rready, rlast;
    logic [31:0] araddr;
    logic [7:0] arlen;
    logic [2:0] arsize;
    logic [1:0] arburst, rresp;
    logic [511:0] rdata;
    logic awvalid, wvalid, bready;
    integer cycle = 0, accepted = 0, started = 0, completed = 0;
    integer completion_wait = 0;
    integer writes [0:COMMANDS-1];
    integer returns [0:COMMANDS-1];
    integer descriptor_reads [0:COMMANDS-1];
    integer ar_rows [0:COMMANDS-1], ar_blocks [0:COMMANDS-1];
    logic [31:0] queue_addr [0:127];
    integer queue_beats [0:127], queue_command [0:127];
    integer head = 0, tail = 0, response_beat = 0;
    logic stalled = 0, held_write;
    logic [14:0] held_addr;
    logic [511:0] held_data;
    logic completion_stalled = 0, held_fault;
    logic [ROB_AGE_W-1:0] held_age;

    function automatic integer nrows(input integer id);
        case (id)
            0, 1, 5: nrows = 2;
            2, 4: nrows = 3;
            default: nrows = 1;
        endcase
    endfunction
    function automatic integer nblocks(input integer id);
        case (id)
            0: nblocks = 4;
            1: nblocks = 65;
            2: nblocks = 2;
            3: nblocks = 64;
            4: nblocks = 3;
            default: nblocks = 255;
        endcase
    endfunction
    function automatic [31:0] ddr_base(input integer id);
        ddr_base = 32'h80000000 + 32'(id * 'h100000) +
            ((id == 0 || id == 1 || id == 5) ? 32'hfc0 : 32'h40);
    endfunction
    function automatic [31:0] ddr_stride(input integer id);
        ddr_stride = id == 5 ? 32'h10000 : 32'h2000;
    endfunction
    function automatic [14:0] destination(input integer id);
        destination = 15'('h100 + id * 'h600);
    endfunction
    function automatic [ROB_AGE_W-1:0] age(input integer id);
        age = ROB_AGE_W'(125 + id * 29);
    endfunction

    TMA #(.CMD_QUEUE_DEPTH(CMD_QUEUE_DEPTH), .ROB_AGE_W(ROB_AGE_W),
          .DTCM_BASE(DTCM_BASE)) dut (
        .clk(clk), .rst_n(rst_n), .tma_valid_i(tma_valid), .tma_ready_o(tma_ready),
        .tma_rob_age_i(tma_age), .tma_ddr_to_dtcm_i(1'b1),
        .tma_dtcm_line_i(tma_line), .tma_descriptor_line_i(tma_descriptor),
        .tma_stride_lines_i(tma_stride), .tma_rows_i(tma_rows), .tma_row_blocks_i(tma_blocks),
        .dtcm_valid_o(dtcm_valid), .dtcm_ready_i(dtcm_ready), .dtcm_write_o(dtcm_write),
        .dtcm_addr_o(dtcm_addr), .dtcm_wdata_o(dtcm_wdata),
        .dtcm_rvalid_i(dtcm_rvalid), .dtcm_rdata_i(dtcm_rdata), .busy_o(busy),
        .done_valid_o(done_valid), .done_ready_i(done_ready), .done_fault_o(done_fault),
        .done_illegal_o(done_illegal), .done_rob_age_o(done_age), .done_fault_addr_o(done_fault_addr),
        .m_axi_arvalid_o(arvalid), .m_axi_arready_i(arready), .m_axi_araddr_o(araddr),
        .m_axi_arlen_o(arlen), .m_axi_arsize_o(arsize), .m_axi_arburst_o(arburst),
        .m_axi_rvalid_i(rvalid), .m_axi_rready_o(rready), .m_axi_rid_i(1'b0),
        .m_axi_rdata_i(rdata), .m_axi_rresp_i(rresp), .m_axi_rlast_i(rlast),
        .m_axi_awvalid_o(awvalid), .m_axi_awready_i(1'b1),
        .m_axi_wvalid_o(wvalid), .m_axi_wready_i(1'b1),
        .m_axi_bvalid_i(1'b0), .m_axi_bready_o(bready),
        .m_axi_bid_i(1'b0), .m_axi_bresp_i(2'b0)
    );

    assign arready = cycle % 5 >= 2;
    assign rvalid = head < tail;
    assign rlast = response_beat + 1 == queue_beats[head];
    wire [31:0] response_address = queue_addr[head] + 32'(response_beat * 64);
    assign rdata = {16{response_address}};
    assign rresp = head < tail && queue_command[head] == 2 && returns[2] == 1 ? 2'b10 : 2'b00;
    // 首命令长时间占用执行端，使后续命令在顶层 FIFO 排队。
    assign dtcm_ready = cycle > 40 && (dtcm_write ? cycle % 13 >= 7 : cycle % 5 >= 2);
    assign done_ready = completion_wait >= 10;

    always @(posedge clk) begin : monitor
        integer id, row_id, block_id, remaining, page_blocks, expected_beats;
        logic [31:0] expected_addr;
        if (!rst_n) begin
            cycle <= 0;
            dtcm_rvalid <= 0;
            head <= 0;
            tail <= 0;
            response_beat <= 0;
            completion_wait <= 0;
            stalled <= 0;
            completion_stalled <= 0;
            accepted = 0;
            started = 0;
            completed = 0;
            for (integer i = 0; i < COMMANDS; i++) begin
                writes[i] = 0;
                returns[i] = 0;
                descriptor_reads[i] = 0;
                ar_rows[i] = 0;
                ar_blocks[i] = 0;
            end
        end else begin
            cycle <= cycle + 1;
            if (tma_valid && tma_ready) accepted = accepted + 1;
            if (dut.cmd_start) begin
                if (started != completed) $fatal(1, "Overlapping active commands");
                started = started + 1;
            end
            if (awvalid || wvalid || bready) $fatal(1, "Unexpected AXI write activity");
            if (stalled && (!dtcm_valid || dtcm_write !== held_write ||
                dtcm_addr !== held_addr || dtcm_wdata !== held_data))
                $fatal(1, "DTCM request changed under backpressure");
            stalled <= dtcm_valid && !dtcm_ready;
            if (dtcm_valid && !dtcm_ready) begin
                held_write <= dtcm_write;
                held_addr <= dtcm_addr;
                held_data <= dtcm_wdata;
            end
            dtcm_rvalid <= dtcm_valid && dtcm_ready && !dtcm_write;
            if (dtcm_valid && dtcm_ready) begin
                id = completed;
                if (started != completed + 1) $fatal(1, "DTCM request without active command");
                if (!dtcm_write) begin
                    if (dtcm_addr !== 15'('h4000 + id) || dtcm_wdata != 0)
                        $fatal(1, "Incorrect descriptor address or read fields");
                    descriptor_reads[id] = descriptor_reads[id] + 1;
                    if (descriptor_reads[id] != 1) $fatal(1, "Duplicate descriptor request");
                    dtcm_rdata <= {448'hfeed, (ddr_stride(id) >> 6), (ddr_base(id) >> 6)};
                end else begin
                    row_id = writes[id] / nblocks(id);
                    block_id = writes[id] % nblocks(id);
                    expected_addr = ddr_base(id) + 32'(row_id) * ddr_stride(id) + 32'(block_id * 64);
                    if (dtcm_addr !== 15'(destination(id) + row_id * 512 + block_id) ||
                        dtcm_wdata !== {16{expected_addr}})
                        $fatal(1, "Incorrect DTCM write command=%0d block=%0d", id, writes[id]);
                    writes[id] = writes[id] + 1;
                end
            end
            if (arvalid && arready) begin
                id = completed;
                if (descriptor_reads[id] != 1 || ar_rows[id] >= nrows(id))
                    $fatal(1, "Early or extra AXI request");
                expected_addr = ddr_base(id) + 32'(ar_rows[id]) * ddr_stride(id) + 32'(ar_blocks[id] * 64);
                remaining = nblocks(id) - ar_blocks[id];
                page_blocks = (4096 - int'(expected_addr[11:0])) / 64;
                expected_beats = remaining < page_blocks ? remaining : page_blocks;
                if (araddr !== expected_addr || int'(arlen) + 1 != expected_beats ||
                    arsize != 6 || arburst != 1) $fatal(1, "Incorrect AXI burst");
                queue_addr[tail] <= araddr;
                queue_beats[tail] <= expected_beats;
                queue_command[tail] <= id;
                tail <= tail + 1;
                ar_blocks[id] = ar_blocks[id] + expected_beats;
                if (ar_blocks[id] == nblocks(id)) begin
                    ar_blocks[id] = 0;
                    ar_rows[id] = ar_rows[id] + 1;
                end
            end
            if (rvalid && rready) begin
                returns[queue_command[head]] <= returns[queue_command[head]] + 1;
                if (rlast) begin
                    head <= head + 1;
                    response_beat <= 0;
                end else response_beat <= response_beat + 1;
            end
            if (completion_stalled && (!done_valid || done_age !== held_age || done_fault !== held_fault))
                $fatal(1, "Completion changed under backpressure");
            completion_stalled <= done_valid && !done_ready;
            if (done_valid) begin
                id = completed;
                if (done_age !== age(id) || done_fault !== (id == 2) || done_illegal ||
                    done_fault_addr != 0 || descriptor_reads[id] != 1 ||
                    writes[id] != (id == 2 ? 1 : nrows(id) * nblocks(id)) ||
                    returns[id] != nrows(id) * nblocks(id) || ar_rows[id] != nrows(id) || head != tail)
                    $fatal(1, "Incorrect completion command=%0d age=%h", id, done_age);
                if (!busy || dtcm_valid || arvalid || started != completed + 1)
                    $fatal(1, "Activity or next command during completion hold");
                held_age <= done_age;
                held_fault <= done_fault;
                completion_wait <= completion_wait + 1;
                if (done_ready) begin
                    $display("PASS top command=%0d age=%h writes=%0d fault=%b", id, done_age, writes[id], done_fault);
                    completed = completed + 1;
                end
            end else completion_wait <= 0;
        end
    end

    initial begin
        repeat (3) @(negedge clk);
        rst_n = 1;
        for (integer id = 0; id < COMMANDS; id++) begin
            @(negedge clk);
            tma_age = age(id);
            tma_line = BASE_LINE + destination(id);
            tma_descriptor = BASE_LINE + 15'('h4000 + id);
            tma_stride = 512;
            tma_rows = 10'(nrows(id));
            tma_blocks = 8'(nblocks(id));
            tma_valid = 1;
            do @(posedge clk); while (!tma_ready);
            @(negedge clk);
            tma_valid = 0;
            {tma_age, tma_line, tma_descriptor, tma_stride, tma_rows, tma_blocks} = '1;
        end
        wait (completed == COMMANDS);
        repeat (4) @(negedge clk);
        if (busy || done_valid || dtcm_valid || arvalid || !tma_ready || accepted != COMMANDS)
            $fatal(1, "Engine failed to return idle");
        $display("PASS: TMA queued Loads, descriptors, 4KB bursts, DTCM conversion, errors and ROB completion");
        $finish;
    end
    initial begin
        #200000;
        $fatal(1, "Timeout");
    end
endmodule

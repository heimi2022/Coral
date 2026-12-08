`timescale 1ns/1ps

module transpose_shallow_fifo_tb;
    reg clock = 1'b0;
    always #5 clock = !clock;
    reg rst_n = 1'b0;

    reg push_valid = 1'b0;
    wire push_ready;
    reg [511:0] push_data = '0;
    reg response_ready = 1'b0;
    wire response_valid;
    wire [511:0] response_data;

    reg fifo_mode = 1'b1;
    reg transpose_write_valid = 1'b0;
    reg transpose_read_valid = 1'b0;
    wire transpose_read_ready;
    reg [5:0] fill_row = '0;
    localparam [511:0] TRANSPOSE_DATA = {8{64'habc1_2317_4526_7890}};

    transpose_buffer sram (
        .clock(clock), .rst_n(rst_n),
        .fifo_mode_i(fifo_mode), .fifo_push_valid_i(push_valid), .fifo_push_ready_o(push_ready),
        .fill_row_i(fill_row),
        .drain_column_i(4'b0), .drain_row_block_i(2'b0),
        .write_valid_i(transpose_write_valid), .write_buffer_i(1'b1),
        .write_data_i(push_data),
        .read_valid_i(transpose_read_valid), .read_ready_o(transpose_read_ready),
        .read_buffer_i(1'b1),
        .read_valid_o(response_valid), .read_response_ready_i(response_ready),
        .read_data_o(response_data)
    );

    integer pushed = 0;
    integer popped = 0;
    reg [511:0] expected [0:3];
    reg [15:0] random_q = 16'hca71;

    task automatic step(input bit push, input bit ready);
        @(negedge clock);
        push_valid = push;
        response_ready = ready;
        for (integer lane = 0; lane < 16; lane++)
            push_data[lane*32 +: 32] = 32'hfab312c7 ^ (32'h01399563 * (pushed * 16 + lane));

        @(posedge clock);
        if (sram.write_fire && sram.read_fire && sram.write_buffer == sram.read_buffer)
            $fatal(1, "Read/write collision on a single-port group");
        if (response_valid) begin
            if (pushed == popped || response_data !== expected[popped % 4])
                $fatal(1, "Missing or incorrect response at beat %0d", popped);
            if (response_ready)
                popped++;
        end
        if (push_valid && push_ready) begin
            if (pushed - popped >= 4)
                $fatal(1, "FIFO accepted more than four beats");
            expected[pushed % 4] = push_data;
            pushed++;
        end
        #2;
    endtask

    initial begin
        repeat (2) @(negedge clock);
        rst_n = 1'b1;
        step(1, 0);
        if (pushed != 1 || response_valid)
            $fatal(1, "Unexpected first write timing");
        step(1, 0);
        if (pushed != 2 || !response_valid)
            $fatal(1, "First response must be available after one SRAM read cycle");
        repeat (5) step(1, 0);
        if (pushed != 4 || popped != 0)
            $fatal(1, "FIFO must hold four beats during a response stall");

        step(0, 1);
        step(1, 1);
        if (pushed != 4 || popped != 2)
            $fatal(1, "Same-group read must take priority over a write");
        repeat (4) step(0, 1);
        if (pushed != popped || response_valid)
            $fatal(1, "FIFO failed to drain");

        // After the first two cycles, both ports should transfer on every clock.
        repeat (32) step(1, 1);
        if (pushed != 36 || popped != 34)
            $fatal(1, "Continuous read/write traffic lost throughput");

        for (integer cycle = 0; cycle < 512; cycle++) begin
            random_q = {random_q[14:0], random_q[15] ^ random_q[13] ^ random_q[12] ^ random_q[10]};
            step(random_q[0] || random_q[1], random_q[2]);
        end
        repeat (5) step(0, 1);
        if (pushed != popped || response_valid)
            $fatal(1, "FIFO failed to drain after randomized traffic");

        repeat (4) step(1, 0);
        @(negedge clock);
        rst_n = 1'b0;
        push_valid = 1'b0;
        pushed = 0;
        popped = 0;
        @(negedge clock);
        rst_n = 1'b1;
        step(0, 1);
        if (response_valid)
            $fatal(1, "Reset left a stale response");
        step(1, 1);
        repeat (3) step(0, 1);
        if (pushed != 1 || popped != 1 || response_valid)
            $fatal(1, "FIFO failed to restart after reset");

        @(negedge clock);
        fifo_mode = 1'b0;
        transpose_write_valid = 1'b1;
        push_data = TRANSPOSE_DATA;
        for (integer row = 0; row < 16; row++) begin
            fill_row = 6'(row);
            @(negedge clock);
        end
        transpose_write_valid = 1'b0;
        transpose_read_valid = 1'b1;
        @(posedge clock);
        if (!transpose_read_ready || push_ready)
            $fatal(1, "Incorrect ready signals in transpose mode");
        #2;
        if (!response_valid || response_data !== {16{TRANSPOSE_DATA[31:0]}})
            $fatal(1, "Transpose access failed after switching from FIFO mode");
        @(negedge clock);
        transpose_read_valid = 1'b0;
        @(posedge clock);
        #2;
        @(negedge clock);
        fifo_mode = 1'b1;
        step(1, 1);
        repeat (3) step(0, 1);
        if (pushed != 2 || popped != 2 || response_valid)
            $fatal(1, "FIFO failed to restart after transpose access");

        $display("PASS: four-entry FIFO, full-rate streaming, stalls, wraparound, reset and mode switching");
        $finish;
    end
endmodule

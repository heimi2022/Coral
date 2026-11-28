`timescale 1ns/1ps

module dtcm_256kb_tb;
    logic clock = 1'b0;
    logic reset = 1'b1;
    logic access_valid = 1'b0;
    logic write = 1'b0;
    logic [3:0] bank_enable = 4'hf;
    logic [11:0] addr = '0;
    logic [511:0] wdata = '0;
    logic [63:0] wmask = '0;
    wire [511:0] rdata;
    logic port1_valid = 1'b0;
    logic [11:0] port1_addr = '0;
    logic port2_valid = 1'b0;
    logic [11:0] port2_addr = '0;
    logic [511:0] port2_wdata = '0;
    logic [63:0] port2_wmask = '0;
    wire port0_ready;
    wire port1_ready;
    wire port2_ready;
    wire port0_rvalid;
    wire port1_rvalid;
    wire [511:0] port1_rdata;

    logic [511:0] reference_data [0:4095];
    logic [31:0] random_state = 32'hd7c0256b;
    integer reads = 0;
    integer writes = 0;
    integer disabled_accesses = 0;
    integer port_grants [0:2] = '{0, 0, 0};
    logic [2:0] last_accepted;

    always #10 clock = ~clock;

    DTCM_256KB dut (
        .clock  (clock),
        .reset  (reset),
        .bank_enable0 (bank_enable & {4{access_valid}}),
        .write0 (write),
        .addr0  (addr),
        .wdata0 (wdata),
        .wmask0 (wmask),
        .ready0 (port0_ready),
        .rvalid0 (port0_rvalid),
        .rdata0 (rdata),
        .valid1 (port1_valid),
        .addr1  (port1_addr),
        .ready1 (port1_ready),
        .rvalid1 (port1_rvalid),
        .rdata1 (port1_rdata),
        .valid2 (port2_valid),
        .addr2 (port2_addr),
        .wdata2 (port2_wdata),
        .wmask2 (port2_wmask),
        .ready2 (port2_ready)
    );

    function automatic logic [511:0] pattern(input integer row, input bit invert);
        for (integer word_idx = 0; word_idx < 16; word_idx++) begin
            pattern[word_idx * 32 +: 32] =
                (32'h35a9c781 ^ (32'h01010101 * word_idx) ^ (32'h00010001 * row)) ^
                {32{invert}};
        end
    endfunction

    function automatic logic [31:0] next_random();
        random_state = random_state ^ (random_state << 13);
        random_state = random_state ^ (random_state >> 17);
        random_state = random_state ^ (random_state << 5);
        return random_state;
    endfunction

    // Every call occupies one cycle, including back-to-back unit changes.
    task automatic access(
        input bit access_enable,
        input bit access_write,
        input logic [11:0] row,
        input logic [511:0] data,
        input logic [63:0] mask
    );
        @(negedge clock);
        access_valid = access_enable;
        write = access_write;
        addr = row;
        wdata = data;
        wmask = mask;
        @(posedge clock);
        if (access_enable && !port0_ready) begin
            $fatal(1, "Unexpected port 0 stall without a same-unit conflict");
        end
        #3;
        if (port0_rvalid !== (access_enable && !access_write)) begin
            $fatal(1, "Port 0 response valid mismatch");
        end
        if (access_enable && access_write) begin
            for (integer byte_idx = 0; byte_idx < 64; byte_idx++) begin
                if (bank_enable[byte_idx / 16] && mask[byte_idx]) begin
                    reference_data[row][byte_idx * 8 +: 8] = data[byte_idx * 8 +: 8];
                end
            end
            writes++;
        end else if (access_enable) begin
            for (integer bank_idx = 0; bank_idx < 4; bank_idx++) begin
                if (bank_enable[bank_idx] &&
                    rdata[bank_idx * 128 +: 128] !==
                    reference_data[row][bank_idx * 128 +: 128]) begin
                    $display("FAIL row=%0d unit=%0d bank=%0d expected=%032h actual=%032h",
                             row, row[11:10], bank_idx,
                             reference_data[row][bank_idx * 128 +: 128],
                             rdata[bank_idx * 128 +: 128]);
                    $fatal(1, "DTCM read mismatch");
                end
            end
            reads++;
        end else begin
            disabled_accesses++;
        end
    endtask

    task automatic read_row(input logic [11:0] row);
        bank_enable = 4'hf;
        access(1'b1, 1'b0, row, '1, '1);
    endtask

    task automatic read_port1(input logic [11:0] row);
        @(negedge clock);
        port1_valid = 1'b1;
        port1_addr = row;
        @(posedge clock);
        if (!port1_ready) begin
            $fatal(1, "Unexpected port 1 stall without a same-unit conflict");
        end
        #3;
        if (!port1_rvalid || port1_rdata !== reference_data[row]) begin
            $fatal(1, "Port 1 read mismatch at row %0d", row);
        end
    endtask

    // Check one cycle of concurrent traffic against a byte-level reference.
    task automatic concurrent_cycle;
        logic accepted0, accepted1, accepted2;
        logic [511:0] expected0, expected1;
        @(posedge clock);
        accepted0 = port0_ready;
        accepted1 = port1_ready;
        accepted2 = port2_ready;
        last_accepted = {accepted2, accepted1, accepted0};
        expected0 = reference_data[addr];
        expected1 = reference_data[port1_addr];
        if ((accepted0 && (!access_valid || bank_enable == 0)) ||
            (accepted1 && !port1_valid) || (accepted2 && !port2_valid)) begin
            $fatal(1, "Idle port was granted");
        end
        if ((accepted0 && accepted1 && addr[11:10] == port1_addr[11:10]) ||
            (accepted0 && accepted2 && addr[11:10] == port2_addr[11:10]) ||
            (accepted1 && accepted2 && port1_addr[11:10] == port2_addr[11:10])) begin
            $fatal(1, "Multiple grants to the same single-port unit");
        end
        for (integer unit_idx = 0; unit_idx < 4; unit_idx++) begin
            if (((access_valid && bank_enable != 0 && addr[11:10] == 2'(unit_idx)) ||
                 (port1_valid && port1_addr[11:10] == 2'(unit_idx)) ||
                 (port2_valid && port2_addr[11:10] == 2'(unit_idx))) &&
                !((accepted0 && addr[11:10] == 2'(unit_idx)) ||
                  (accepted1 && port1_addr[11:10] == 2'(unit_idx)) ||
                  (accepted2 && port2_addr[11:10] == 2'(unit_idx)))) begin
                $fatal(1, "Active SRAM unit did not grant any request");
            end
        end
        if (accepted0 && write) begin
            for (integer byte_idx = 0; byte_idx < 64; byte_idx++) begin
                if (bank_enable[byte_idx / 16] && wmask[byte_idx]) begin
                    reference_data[addr][byte_idx * 8 +: 8] = wdata[byte_idx * 8 +: 8];
                end
            end
        end
        if (accepted2) begin
            for (integer byte_idx = 0; byte_idx < 64; byte_idx++) begin
                if (port2_wmask[byte_idx]) begin
                    reference_data[port2_addr][byte_idx * 8 +: 8] =
                        port2_wdata[byte_idx * 8 +: 8];
                end
            end
        end
        port_grants[0] += int'(accepted0);
        port_grants[1] += int'(accepted1);
        port_grants[2] += int'(accepted2);
        #3;
        if (port0_rvalid !== (accepted0 && !write) || port1_rvalid !== accepted1) begin
            $fatal(1, "Read response valid does not match accepted requests");
        end
        if (accepted0 && !write) begin
            for (integer bank_idx = 0; bank_idx < 4; bank_idx++) begin
                if (bank_enable[bank_idx] && rdata[bank_idx * 128 +: 128] !==
                    expected0[bank_idx * 128 +: 128]) begin
                    $fatal(1, "Concurrent LSU read mismatch at row %0d", addr);
                end
            end
        end
        if (accepted1 && port1_rdata !== expected1) begin
            $fatal(1, "Concurrent matrix read mismatch at row %0d", port1_addr);
        end
    endtask

    initial begin : run
        logic [63:0] mask;
        logic [511:0] data;
        logic [511:0] held_data;
        logic [11:0] row;
        logic [31:0] choice;

        repeat (3) @(negedge clock);
        reset = 1'b0;

        // Unique contents expose row aliasing and swapped 16-byte lanes.
        for (integer i = 0; i < 4096; i++) begin
            access(1'b1, 1'b1, 12'(i), pattern(i, 1'b0), '1);
        end
        for (integer i = 0; i < 4096; i++) begin
            read_row(12'(i));
        end
        $display("PASS full-capacity address and lane mapping");

        // Alternate units on every cycle, then reverse direction at boundaries.
        for (integer local_row = 0; local_row < 1024; local_row++) begin
            for (integer unit_idx = 3; unit_idx >= 0; unit_idx--) begin
                read_row(12'(unit_idx * 1024 + local_row));
            end
        end
        for (integer i = 4095; i >= 0; i--) begin
            access(1'b1, 1'b1, 12'(i), pattern(i, 1'b1), '1);
            read_row(12'(i));
        end
        $display("PASS consecutive unit switches and inverted full-capacity data");

        // Walking byte enables cover every lane in the first/last row of each unit.
        for (integer unit_idx = 0; unit_idx < 4; unit_idx++) begin
            for (integer edge_idx = 0; edge_idx < 2; edge_idx++) begin
                row = 12'(unit_idx * 1024 + edge_idx * 1023);
                for (integer byte_idx = 0; byte_idx < 64; byte_idx++) begin
                    mask = 64'b1 << byte_idx;
                    data = ~reference_data[row];
                    access(1'b1, 1'b1, row, data, mask);
                    read_row(row);
                end
                access(1'b1, 1'b1, row, '0, '0);
                read_row(row);
                access(1'b1, 1'b1, row, '0, 64'haaaaaaaaaaaaaaaa);
                read_row(row);
                access(1'b1, 1'b1, row, '1, 64'h5555555555555555);
                read_row(row);
            end
        end
        $display("PASS byte masks, zero masks and untouched-byte preservation");

        for (integer unit_idx = 0; unit_idx < 4; unit_idx++) begin
            row = 12'(unit_idx * 1024 + 17);
            access(1'b0, 1'b1, row, ~reference_data[row], '1);
            read_row(row);

            // Changing the request address without another rising edge must
            // not redirect the response from the read that just completed.
            held_data = rdata;
            addr = row ^ 12'hc00;
            #1;
            if (rdata !== held_data) begin
                $fatal(1, "Read response depends on the next request address");
            end
            access(1'b0, 1'b0, row ^ 12'hc00, '0, '0);
            if (rdata !== held_data) begin
                $fatal(1, "Disabled read changes the previous read response");
            end
        end
        $display("PASS disabled accesses and registered read-unit selection");

        // Deterministic random traffic mixes reads, writes and disabled cycles.
        for (integer i = 0; i < 10000; i++) begin
            choice = next_random();
            row = 12'(next_random());
            mask[31:0] = next_random();
            mask[63:32] = next_random();
            for (integer word_idx = 0; word_idx < 16; word_idx++) begin
                data[word_idx * 32 +: 32] = next_random();
            end
            access(choice[2:0] != 0, choice[3], row, data, mask);
            // Read back writes immediately to detect corruption at its source.
            if ((choice[2:0] != 0) && choice[3]) begin
                read_row(row);
            end
        end
        for (integer i = 0; i < 4096; i++) begin
            read_row(12'(i));
        end
        $display("PASS randomized traffic and final full-capacity readback");

        // A partial read updates only the selected 16-byte macro output.
        row = 12'(2 * 1024 + 41);
        read_row(row);
        held_data = rdata;
        bank_enable = 4'b0100;
        access(1'b1, 1'b0, row + 1'b1, '0, '0);
        for (integer bank_idx = 0; bank_idx < 4; bank_idx++) begin
            if (bank_idx == 2) begin
                if (rdata[bank_idx * 128 +: 128] !==
                    reference_data[row + 1'b1][bank_idx * 128 +: 128]) begin
                    $fatal(1, "Selected bank did not return requested row");
                end
            end else if (rdata[bank_idx * 128 +: 128] !==
                         held_data[bank_idx * 128 +: 128]) begin
                $fatal(1, "Unselected bank output changed during partial read");
            end
        end

        // A partial write cannot modify data held in disabled macro banks.
        bank_enable = 4'b0010;
        access(1'b1, 1'b1, row, ~reference_data[row], '1);
        read_row(row);
        $display("PASS selective read/write bank enables");

        // All three ports access different 64 KiB units in the same cycle.
        row = 12'(73);
        @(negedge clock);
        bank_enable = 4'b0010;
        access_valid = 1'b1;
        write = 1'b1;
        addr = row;
        wdata = pattern(row, 1'b0);
        wmask = '1;
        port1_valid = 1'b1;
        port1_addr = 12'(1024 + 91);
        port2_valid = 1'b1;
        port2_addr = 12'(2048 + 91);
        port2_wdata = pattern(2048 + 91, 1'b1);
        port2_wmask = 64'h5555aaaaaaaa5555;
        concurrent_cycle();
        if (last_accepted !== 3'b111) begin
            $fatal(1, "Different-unit requests did not proceed in parallel");
        end
        @(negedge clock);
        port1_valid = 1'b0;
        port2_valid = 1'b0;
        access_valid = 1'b0;
        read_row(row);
        @(negedge clock);
        access_valid = 1'b0;
        read_port1(12'(2048 + 91));
        $display("PASS three-port parallel access and matrix byte-masked write");

        // Nine cycles of three-way contention must serve each port three times.
        for (integer port_idx = 0; port_idx < 3; port_idx++) begin
            port_grants[port_idx] = 0;
        end
        @(negedge clock);
        access_valid = 1'b1;
        write = 1'b0;
        bank_enable = 4'hf;
        addr = 12'd144;
        port1_valid = 1'b1;
        port1_addr = 12'd145;
        port2_valid = 1'b1;
        port2_addr = 12'd144;
        port2_wdata = pattern(144, 1'b1);
        port2_wmask = '1;
        repeat (9) begin
            concurrent_cycle();
        end
        for (integer port_idx = 0; port_idx < 3; port_idx++) begin
            if (port_grants[port_idx] != 3) begin
                $fatal(1, "Three-way arbitration starved port %0d", port_idx);
            end
        end
        $display("PASS three-way round-robin and same-row read/write ordering");

        // With any one port inactive, the remaining two must alternate grants.
        for (integer idle_port = 0; idle_port < 3; idle_port++) begin
            @(negedge clock);
            for (integer port_idx = 0; port_idx < 3; port_idx++) begin
                port_grants[port_idx] = 0;
            end
            access_valid = idle_port != 0;
            port1_valid = idle_port != 1;
            port2_valid = idle_port != 2;
            repeat (6) begin
                concurrent_cycle();
            end
            for (integer port_idx = 0; port_idx < 3; port_idx++) begin
                if (port_grants[port_idx] != (port_idx == idle_port ? 0 : 3)) begin
                    $fatal(1, "Two-way arbitration incorrect for idle port %0d", idle_port);
                end
            end
        end
        $display("PASS all two-port contention pairs");

        // Keep stalled requests stable; replace a request only after acceptance.
        @(negedge clock);
        access_valid = 1'b0;
        port1_valid = 1'b0;
        port2_valid = 1'b0;
        last_accepted = '0;
        for (integer cycle = 0; cycle < 3000; cycle++) begin
            @(negedge clock);
            if (!access_valid || last_accepted[0]) begin
                choice = next_random();
                access_valid = choice[0];
                write = choice[1];
                bank_enable = choice[5:2] | 4'b0001;
                addr = 12'(next_random());
                wmask = {next_random(), next_random()};
                for (integer word_idx = 0; word_idx < 16; word_idx++) begin
                    wdata[word_idx * 32 +: 32] = next_random();
                end
            end
            if (!port1_valid || last_accepted[1]) begin
                choice = next_random();
                port1_valid = choice[0];
                port1_addr = 12'(next_random());
            end
            if (!port2_valid || last_accepted[2]) begin
                choice = next_random();
                port2_valid = choice[0];
                port2_addr = 12'(next_random());
                port2_wmask = {next_random(), next_random()};
                for (integer word_idx = 0; word_idx < 16; word_idx++) begin
                    port2_wdata[word_idx * 32 +: 32] = next_random();
                end
            end
            concurrent_cycle();
        end
        @(negedge clock);
        access_valid = 1'b0;
        port1_valid = 1'b0;
        port2_valid = 1'b0;
        access(1'b0, 1'b0, '0, '0, '0);
        if (port0_rvalid || port1_rvalid) begin
            $fatal(1, "Read valid did not clear after idle cycle");
        end
        for (integer i = 0; i < 4096; i++) begin
            read_row(12'(i));
        end
        $display("PASS concurrent random traffic, stalled requests and full readback");

        $display("PASS DTCM_256KB reads=%0d writes=%0d disabled=%0d",
                 reads, writes, disabled_accesses);
        $finish;
    end

    initial begin
        #2000000;
        $fatal(1, "DTCM test timeout");
    end
endmodule

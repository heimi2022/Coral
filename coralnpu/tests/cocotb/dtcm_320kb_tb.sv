`timescale 1ns/1ps

module dtcm_320kb_tb;
    logic clock = 1'b0;
    logic reset = 1'b1;
    logic [3:0] bank_enable0 = '0;
    logic write0 = 1'b0;
    logic [12:0] addr0 = '0;
    logic [511:0] wdata0 = '0;
    logic [63:0] wmask0 = '0;
    wire ready0, rvalid0;
    wire [511:0] rdata0;
    logic valid1 = 1'b0;
    logic [11:0] addr1 = '0;
    wire ready1, rvalid1;
    wire [511:0] rdata1;
    logic valid2 = 1'b0;
    logic [11:0] addr2 = '0;
    logic [511:0] wdata2 = '0;
    logic [63:0] wmask2 = '0;
    wire ready2;

    logic [511:0] reference_data [0:5119];
    logic [31:0] random_state = 32'h320b5eed;
    integer grants1 = 0;
    integer grants2 = 0;

    always #10 clock = ~clock;

    DTCM_320KB dut (.*);

    function automatic logic [511:0] pattern(input integer row);
        for (integer i = 0; i < 16; i++) begin
            pattern[i*32 +: 32] = 32'h35a9c781 ^ (32'h01010101 * i) ^
                                  (32'h00010001 * row);
        end
    endfunction

    function automatic logic [31:0] next_random();
        random_state = random_state ^ (random_state << 13);
        random_state = random_state ^ (random_state >> 17);
        random_state = random_state ^ (random_state << 5);
        return random_state;
    endfunction

    task automatic check_cycle;
        logic accepted0, accepted1, accepted2;
        logic [511:0] expected0, expected1;
        @(posedge clock);
        accepted0 = ready0;
        accepted1 = ready1;
        accepted2 = ready2;
        if (accepted0 !== ((|bank_enable0) && addr0 < 13'd5120))
            $fatal(1, "Port 0 ready mismatch at row %0d", addr0);
        if ((accepted1 && !valid1) || (accepted2 && !valid2))
            $fatal(1, "Inactive matrix port accepted");
        if (accepted1 && accepted2 && addr1[11:10] == addr2[11:10])
            $fatal(1, "Matrix read/write granted to the same single-port unit");
        if (valid1 || valid2) begin
            // All concurrent cases keep port 0 in its dedicated unit.
            if (addr0[12:10] != 3'd4 || !accepted0)
                $fatal(1, "Dedicated port 0 access blocked by matrix traffic");
            if (valid1 && valid2 && addr1[11:10] == addr2[11:10]) begin
                if ({accepted2, accepted1} != 2'b01 &&
                    {accepted2, accepted1} != 2'b10)
                    $fatal(1, "Contended matrix unit must serve one request");
            end else if (accepted1 !== valid1 || accepted2 !== valid2) begin
                $fatal(1, "Independent matrix ports stalled");
            end
        end
        if (accepted0) expected0 = reference_data[addr0];
        if (accepted1) expected1 = reference_data[addr1];
        if (accepted0 && write0) begin
            for (integer b = 0; b < 64; b++)
                if (bank_enable0[b/16] && wmask0[b])
                    reference_data[addr0][b*8 +: 8] = wdata0[b*8 +: 8];
        end
        if (accepted2) begin
            for (integer b = 0; b < 64; b++)
                if (wmask2[b])
                    reference_data[addr2][b*8 +: 8] = wdata2[b*8 +: 8];
        end
        grants1 += int'(accepted1);
        grants2 += int'(accepted2);
        #3;
        if (rvalid0 !== (accepted0 && !write0) || rvalid1 !== accepted1)
            $fatal(1, "Response valid mismatch");
        if (accepted0 && !write0) begin
            for (integer b = 0; b < 4; b++)
                if (bank_enable0[b] && rdata0[b*128 +: 128] !== expected0[b*128 +: 128])
                    $fatal(1, "Port 0 data mismatch row=%0d bank=%0d", addr0, b);
        end
        if (accepted1 && rdata1 !== expected1)
            $fatal(1, "Matrix data mismatch row=%0d", addr1);
    endtask

    task automatic access0(input logic [12:0] row, input bit writing,
                           input logic [3:0] banks, input logic [63:0] mask,
                           input logic [511:0] data);
        @(negedge clock);
        addr0 = row;
        write0 = writing;
        bank_enable0 = banks;
        wmask0 = mask;
        wdata0 = data;
        check_cycle();
    endtask

    initial begin : run
        logic [31:0] choice;
        logic [12:0] row;
        logic [511:0] held_data;
        repeat (3) @(negedge clock);
        reset = 1'b0;

        for (integer i = 0; i < 5120; i++)
            access0(13'(i), 1'b1, 4'hf, '1, pattern(i));
        for (integer i = 0; i < 5120; i++)
            access0(13'(i), 1'b0, 4'hf, '0, '0);
        $display("PASS full 320 KiB capacity and no address aliasing");

        // Consecutive shared/dedicated reads exercise the registered return mux.
        for (integer i = 0; i < 1024; i++) begin
            access0(13'(4096+i), 1'b0, 4'hf, '0, '0);
            access0(13'(3072+i), 1'b0, 4'hf, '0, '0);
        end
        access0(13'd5119, 1'b0, 4'hf, '0, '0);
        held_data = rdata0;
        addr0 = 13'd0;
        #1;
        if (rdata0 !== held_data) $fatal(1, "Read mux follows unaccepted address");
        access0(13'd0, 1'b0, 4'h0, '0, '0);
        if (rdata0 !== held_data) $fatal(1, "Idle changes held response");
        $display("PASS shared/dedicated boundary and registered read selection");

        for (integer edge_idx = 0; edge_idx < 2; edge_idx++) begin
            row = edge_idx == 0 ? 13'd4096 : 13'd5119;
            for (integer b = 0; b < 64; b++) begin
                access0(row, 1'b1, 4'hf, 64'b1 << b, ~reference_data[row]);
                access0(row, 1'b0, 4'hf, '0, '0);
            end
            for (integer b = 0; b < 4; b++) begin
                access0(row, 1'b1, 4'b1 << b, '1, ~reference_data[row]);
                access0(row, 1'b0, 4'hf, '0, '0);
            end
            access0(row, 1'b1, 4'hf, '0, '0);
            access0(row, 1'b0, 4'hf, '0, '0);
        end
        access0(13'd4096, 1'b0, 4'hf, '0, '0);
        held_data = rdata0;
        access0(13'd4097, 1'b0, 4'b0100, '0, '0);
        for (integer b = 0; b < 4; b++)
            if (b != 2 && rdata0[b*128 +: 128] !== held_data[b*128 +: 128])
                $fatal(1, "Disabled dedicated bank output changed");
        $display("PASS dedicated byte masks and selective bank enables");

        // Invalid high addresses must not alias either physical region.
        for (integer unit_idx = 5; unit_idx < 8; unit_idx++) begin
            access0(13'(unit_idx*1024), 1'b1, 4'hf, '1, '0);
            access0(13'(unit_idx*1024+1023), 1'b0, 4'hf, '0, '0);
        end
        $display("PASS unimplemented addresses do not respond");

        for (integer i = 0; i < 2000; i++) begin
            @(negedge clock);
            choice = next_random();
            bank_enable0 = choice[3:0] | 4'b0001;
            write0 = choice[4];
            addr0 = 13'(4096 + next_random()%1024);
            wmask0 = {next_random(), next_random()};
            wdata0 = pattern(i);
            valid1 = 1'b1;
            addr1 = 12'(next_random());
            valid2 = 1'b1;
            // Different units: all three requests must be accepted every cycle.
            addr2 = {addr1[11:10] + 2'd1, 10'(next_random())};
            wmask2 = {next_random(), next_random()};
            wdata2 = ~pattern(i);
            check_cycle();
        end
        $display("PASS dedicated random traffic with concurrent matrix read/write");

        @(negedge clock);
        grants1 = 0;
        grants2 = 0;
        bank_enable0 = 4'hf;
        write0 = 1'b0;
        addr0 = 13'd5119;
        addr1 = 12'd73;
        addr2 = 12'd73;
        wmask2 = '1;
        wdata2 = pattern(73);
        repeat (20) check_cycle();
        if (grants1 != 10 || grants2 != 10)
            $fatal(1, "Matrix arbitration unfair with dedicated port 0 traffic");
        $display("PASS matrix contention cannot stall dedicated port 0");

        @(negedge clock);
        valid1 = 1'b0;
        valid2 = 1'b0;
        for (integer i = 0; i < 5120; i++)
            access0(13'(i), 1'b0, 4'hf, '0, '0);
        access0('0, 1'b0, '0, '0, '0);
        $display("PASS DTCM_320KB final full-capacity readback");
        $finish;
    end

    initial begin
        #1000000;
        $fatal(1, "DTCM_320KB test timeout");
    end
endmodule

module TMAStore_tb #(parameter bit TEST_FAULT = 1'b0);
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  logic store_valid = 1'b0;
  wire store_ready;
  logic [25:0] store_ddr_line = 26'd63;
  logic [25:0] store_ddr_stride = 26'd128;
  logic [14:0] store_dtcm_line = 15'd100;
  logic [9:0] store_dtcm_stride = 10'd5;
  logic [9:0] store_rows = 10'd2;
  logic [7:0] store_row_blocks = 8'd4;

  wire dtcm_read_valid;
  logic dtcm_read_ready = 1'b1;
  wire [14:0] dtcm_read_addr;
  logic dtcm_rvalid = 1'b0;
  logic [511:0] dtcm_rdata = '0;
  logic response_pending = 1'b0;
  logic [14:0] response_line = '0;

  wire done_valid;
  logic done_ready = 1'b0;

  wire awvalid;
  logic awready = 1'b1;
  wire awid;
  wire [31:0] awaddr;
  wire [7:0] awlen;
  wire [2:0] awsize;
  wire [1:0] awburst;
  wire wvalid;
  logic wready = 1'b1;
  wire [511:0] wdata;
  wire [63:0] wstrb;
  wire wlast;
  wire bvalid;
  wire bready;
  logic bid = 1'b0;
  logic [1:0] bresp = TEST_FAULT ? 2'b10 : 2'b00;
  logic [3:0] b_pending = '0;
  logic release_b = 1'b0;

  integer aw_count = 0;
  integer w_count = 0;
  integer dtcm_count = 0;
  integer cycle_count = 0;
  integer max_outstanding = 0;
  integer done_hold_count = 0;
  logic aw_stalled = 1'b0;
  logic [31:0] stalled_awaddr = '0;
  logic [7:0] stalled_awlen = '0;
  logic w_stalled = 1'b0;
  logic [511:0] stalled_wdata = '0;
  logic stalled_wlast = 1'b0;
  logic [63:0] stalled_wstrb = '0;
  logic dtcm_stalled = 1'b0;
  logic [14:0] stalled_dtcm_addr = '0;

  function automatic [511:0] line_data(input [14:0] line);
    integer byte_idx;
    begin
      for (byte_idx = 0; byte_idx < 64; byte_idx = byte_idx + 1)
        line_data[byte_idx*8 +: 8] = line + byte_idx;
    end
  endfunction

  assign bvalid = release_b && (b_pending != 0);

  always @(negedge clk) begin
    if (rst_n) begin
      awready <= (cycle_count % 5 != 0);
      wready <= (cycle_count % 4 != 0);
      dtcm_read_ready <= (cycle_count % 3 != 1);
    end
  end

  // Model the DTCM's registered, non-backpressurable read response.
  always @(posedge clk) begin
    if (!rst_n) begin
      dtcm_rvalid <= 1'b0;
      dtcm_rdata <= '0;
      response_pending <= 1'b0;
      response_line <= '0;
    end else begin
      dtcm_rvalid <= response_pending;
      if (response_pending)
        dtcm_rdata <= line_data(response_line);
      response_pending <= dtcm_read_valid && dtcm_read_ready;
      if (dtcm_read_valid && dtcm_read_ready)
        response_line <= dtcm_read_addr;
    end
  end

  // Queue one B response for each accepted WLAST, allowing responses to lag writes.
  always @(posedge clk) begin
    if (!rst_n) begin
      b_pending <= '0;
      release_b <= 1'b0;
    end else begin
      case ({wvalid && wready && wlast, bvalid && bready})
        2'b10: b_pending <= b_pending + 1'b1;
        2'b01: b_pending <= b_pending - 1'b1;
        default: ;
      endcase
      if (wvalid && wready && wlast && b_pending == 4'd3)
        release_b <= 1'b1;
    end
  end

  always @(posedge clk) begin
    if (rst_n) begin
      cycle_count <= cycle_count + 1;
      if (dut.axi_outstanding_q > max_outstanding)
        max_outstanding <= dut.axi_outstanding_q;

      if (aw_stalled && (!awvalid || awaddr !== stalled_awaddr || awlen !== stalled_awlen))
        $fatal(1, "AW payload changed under backpressure");
      aw_stalled <= awvalid && !awready;
      if (awvalid && !awready) begin
        stalled_awaddr <= awaddr;
        stalled_awlen <= awlen;
      end

      if (w_stalled && (!wvalid || wdata !== stalled_wdata || wlast !== stalled_wlast ||
          wstrb !== stalled_wstrb))
        $fatal(1, "W payload changed under backpressure");
      w_stalled <= wvalid && !wready;
      if (wvalid && !wready) begin
        stalled_wdata <= wdata;
        stalled_wlast <= wlast;
        stalled_wstrb <= wstrb;
      end

      if (dtcm_stalled && (!dtcm_read_valid || dtcm_read_addr !== stalled_dtcm_addr))
        $fatal(1, "DTCM request changed under backpressure");
      dtcm_stalled <= dtcm_read_valid && !dtcm_read_ready;
      if (dtcm_read_valid && !dtcm_read_ready)
        stalled_dtcm_addr <= dtcm_read_addr;

      if (dtcm_read_valid && dtcm_read_ready) begin
        case (dtcm_count)
          0: if (dtcm_read_addr != 15'd100) $fatal(1, "row 0 block 0 DTCM address mismatch");
          1: if (dtcm_read_addr != 15'd101) $fatal(1, "row 0 block 1 DTCM address mismatch");
          2: if (dtcm_read_addr != 15'd102) $fatal(1, "row 0 block 2 DTCM address mismatch");
          3: if (dtcm_read_addr != 15'd103) $fatal(1, "row 0 block 3 DTCM address mismatch");
          4: if (dtcm_read_addr != 15'd105) $fatal(1, "row 1 block 0 DTCM address mismatch");
          5: if (dtcm_read_addr != 15'd106) $fatal(1, "row 1 block 1 DTCM address mismatch");
          6: if (dtcm_read_addr != 15'd107) $fatal(1, "row 1 block 2 DTCM address mismatch");
          7: if (dtcm_read_addr != 15'd108) $fatal(1, "row 1 block 3 DTCM address mismatch");
          default: $fatal(1, "unexpected DTCM read");
        endcase
        dtcm_count <= dtcm_count + 1;
      end

      if (awvalid && awready) begin
        case (aw_count)
          0: if (awaddr != 32'h00000fc0 || awlen != 0) $fatal(1, "AW[0] mismatch");
          1: if (awaddr != 32'h00001000 || awlen != 2) $fatal(1, "AW[1] mismatch");
          2: if (awaddr != 32'h00002fc0 || awlen != 0) $fatal(1, "AW[2] mismatch");
          3: if (awaddr != 32'h00003000 || awlen != 2) $fatal(1, "AW[3] mismatch");
          default: $fatal(1, "unexpected AW burst");
        endcase
        if (awsize != 3'd6 || awburst != 2'b01 || awid != 1'b0)
          $fatal(1, "AW attributes mismatch");
        aw_count <= aw_count + 1;
      end

      if (wvalid && wready) begin
        case (w_count)
          0: if (wdata !== line_data(15'd100)) $fatal(1, "W[0] data mismatch");
          1: if (wdata !== line_data(15'd101)) $fatal(1, "W[1] data mismatch");
          2: if (wdata !== line_data(15'd102)) $fatal(1, "W[2] data mismatch");
          3: if (wdata !== line_data(15'd103)) $fatal(1, "W[3] data mismatch");
          4: if (wdata !== line_data(15'd105)) $fatal(1, "W[4] data mismatch");
          5: if (wdata !== line_data(15'd106)) $fatal(1, "W[5] data mismatch");
          6: if (wdata !== line_data(15'd107)) $fatal(1, "W[6] data mismatch");
          7: if (wdata !== line_data(15'd108)) $fatal(1, "W[7] data mismatch");
          default: $fatal(1, "unexpected W beat");
        endcase
        if (wstrb != 64'hffff_ffff_ffff_ffff ||
            (wlast !== (w_count == 0 || w_count == 3 || w_count == 4 || w_count == 7)))
          $fatal(1, "W attributes mismatch");
        w_count <= w_count + 1;
      end

      if (done_valid) begin
        if (done_hold_count < 3) begin
          done_hold_count <= done_hold_count + 1;
        end else begin
          done_ready <= 1'b1;
        end
      end

      if (done_valid && done_ready) begin
        if (aw_count != 4 || w_count != 8 || dtcm_count != 8 || max_outstanding != 4)
          $fatal(1, "completion mismatch AW=%0d W=%0d DTCM=%0d max_out=%0d",
            aw_count, w_count, dtcm_count, max_outstanding);
        $display("TMAStore DTCM row-address test PASS (fault=%0b)", TEST_FAULT);
        $finish;
      end

      if (cycle_count > 500)
        $fatal(1, "timeout");
    end
  end

  TMAStore dut (
    .clk(clk), .rst_n(rst_n),
    .store_valid_i(store_valid), .store_ready_o(store_ready),
    .store_ddr_line_i(store_ddr_line), .store_ddr_stride_lines_i(store_ddr_stride),
    .store_dtcm_line_i(store_dtcm_line), .store_dtcm_stride_lines_i(store_dtcm_stride),
    .store_rows_i(store_rows), .store_row_blocks_i(store_row_blocks),
    .dtcm_read_valid_o(dtcm_read_valid), .dtcm_read_ready_i(dtcm_read_ready),
    .dtcm_read_addr_o(dtcm_read_addr), .dtcm_rvalid_i(dtcm_rvalid), .dtcm_rdata_i(dtcm_rdata),
    .done_valid_o(done_valid), .done_ready_i(done_ready),
    .m_axi_awvalid_o(awvalid), .m_axi_awready_i(awready), .m_axi_awid_o(awid),
    .m_axi_awaddr_o(awaddr), .m_axi_awlen_o(awlen), .m_axi_awsize_o(awsize),
    .m_axi_awburst_o(awburst), .m_axi_wvalid_o(wvalid), .m_axi_wready_i(wready),
    .m_axi_wdata_o(wdata), .m_axi_wstrb_o(wstrb), .m_axi_wlast_o(wlast),
    .m_axi_bvalid_i(bvalid), .m_axi_bready_o(bready), .m_axi_bid_i(bid), .m_axi_bresp_i(bresp)
  );

  initial begin
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);
    store_valid = 1'b1;
    do @(posedge clk); while (!store_ready);
    @(negedge clk);
    store_valid = 1'b0;
  end
endmodule

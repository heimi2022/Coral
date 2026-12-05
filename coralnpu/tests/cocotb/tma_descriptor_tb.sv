module tma_descriptor_tb;
    import tma_descriptor_pkg::*;
    logic [7:0] bytes [0:255];
    logic [TMA_DESCRIPTOR_BITS-1:0] line_data;
    tma_descriptor_t descriptor;
    string descriptor_file;

    initial begin
        if (!$value$plusargs("descriptors=%s", descriptor_file))
            $fatal(1, "Pass +descriptors=<C-generated hex file>");
        $readmemh(descriptor_file, bytes);
        if ($bits(descriptor) != 512) $fatal(1, "Descriptor must occupy one 64B line");
        if ($bits(descriptor.ddr_base_line) != 26 || $bits(descriptor.ddr_stride_lines) != 26 ||
            $bits(descriptor.reserved) != 448)
            $fatal(1, "DDR fields must occupy 8B with 56B reserved");
        for (integer sample = 0; sample < 4; sample++) begin
            for (integer i = 0; i < 64; i++)
                line_data[i*8 +: 8] = bytes[sample*64 + i];
            descriptor = line_data;
            if ({descriptor.ddr_base_line, 6'b0} !== (sample == 0 ? 32'h81234000 :
                    sample == 1 ? 32'h45678040 : sample == 2 ? 32'hffffffc0 : 32'd0) ||
                {descriptor.ddr_stride_lines, 6'b0} !== (sample == 0 ? 32'd1024 :
                    sample == 1 ? 32'h00010040 : sample == 2 ? 32'hffffffc0 : 32'd64) ||
                descriptor.reserved !== '0 || descriptor.reserved_base !== '0 ||
                descriptor.reserved_stride !== '0)
                $fatal(1, "C/RTL descriptor layout mismatch, sample=%0d", sample);
        end
        $display("PASS TMA descriptor C/RTL layout, 26bit DDR line/stride and reserved bits");
        $finish;
    end
endmodule

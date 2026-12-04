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
        if ($bits(descriptor.strides) != 32 || $bits(descriptor.shape_control) != 32)
            $fatal(1, "Packed stride and shape fields must each occupy 32 bits");
        for (integer sample = 0; sample < 4; sample++) begin
            for (integer i = 0; i < 64; i++)
                line_data[i*8 +: 8] = bytes[sample*64 + i];
            descriptor = line_data;
            if (descriptor.src_base !== (sample % 2 == 0 ? 32'h81234000 : 32'h00050000) ||
                descriptor.dst_base !== (sample % 2 == 0 ? 32'h00050000 : 32'h81234000) ||
                descriptor.strides.src_stride !== (sample < 2 ?
                    (sample == 0 ? 16'd1024 : 16'd256) :
                    (sample == 2 ? 16'd64 : 16'd65472)) ||
                descriptor.strides.dst_stride !== (sample < 2 ?
                    (sample == 0 ? 16'd256 : 16'd1024) :
                    (sample == 2 ? 16'd65472 : 16'd64)) ||
                descriptor.shape_control.row_blocks !== (sample < 2 ? 15'd4 : 15'd32767) ||
                descriptor.shape_control.rows !== (sample < 2 ? 16'd128 : 16'd65535) ||
                descriptor.shape_control.direction !== (sample % 2 == 0 ?
                    TMA_DDR_TO_DTCM[0] : TMA_DTCM_TO_DDR[0]) ||
                descriptor.reserved !== '0)
                $fatal(1, "C/RTL descriptor layout mismatch, sample=%0d", sample);
        end
        $display("PASS TMA descriptor C/RTL layout, both directions and field limits");
        $finish;
    end
endmodule

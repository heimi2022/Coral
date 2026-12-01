#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/matrix_dma_dtcm_store.XXXXXX")
trap 'rm -rf -- "$build_dir"' EXIT
cd "$repo_dir"

"${IVERILOG:-iverilog}" -g2012 -s matrix_dma_dtcm_store_tb \
    -o "$build_dir/test.vvp" \
    hdl/verilog/matrix/fifo.sv \
    hdl/verilog/matrix/MatrixDmaLoad.sv \
    hdl/verilog/matrix/MatrixDmaStore.sv \
    hdl/verilog/matrix/MatrixReadDataProcess.sv \
    hdl/verilog/matrix/MatrixDma.sv \
    tests/cocotb/matrix_dma_dtcm_store_tb.sv
"${VVP:-vvp}" "$build_dir/test.vvp"

"${IVERILOG:-iverilog}" -g2012 -s matrix_dma_store_64rows_tb \
    -o "$build_dir/64rows.vvp" \
    hdl/verilog/matrix/fifo.sv \
    hdl/verilog/matrix/MatrixDmaStore.sv \
    tests/cocotb/matrix_dma_store_64rows_tb.sv
"${VVP:-vvp}" "$build_dir/64rows.vvp"

for stall_mode in 0 1 2; do
    "${IVERILOG:-iverilog}" -g2012 -s matrix_dma_store_throughput_tb \
        "-Pmatrix_dma_store_throughput_tb.STALL_MODE=$stall_mode" \
        -o "$build_dir/throughput.vvp" \
        hdl/verilog/matrix/fifo.sv \
        hdl/verilog/matrix/MatrixDmaLoad.sv \
        hdl/verilog/matrix/MatrixDmaStore.sv \
        hdl/verilog/matrix/MatrixReadDataProcess.sv \
        hdl/verilog/matrix/MatrixDma.sv \
        tests/cocotb/matrix_dma_store_throughput_tb.sv
    "${VVP:-vvp}" "$build_dir/throughput.vvp"
done

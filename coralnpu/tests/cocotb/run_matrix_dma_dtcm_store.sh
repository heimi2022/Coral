#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/matrix_dma_dtcm_store.XXXXXX")
trap 'rm -rf -- "$build_dir"' EXIT
cd "$repo_dir"

transpose_rtl=(hdl/verilog/sram/transpose/*.v hdl/verilog/sram/transpose/*.sv)

for shape in '3 3' '19 16' '64 16'; do
    read -r rows cols <<< "$shape"
    "${IVERILOG:-iverilog}" -g2012 -s matrix_dma_store_transpose_map_tb \
        "-Pmatrix_dma_store_transpose_map_tb.ROWS=$rows" \
        "-Pmatrix_dma_store_transpose_map_tb.COLS=$cols" \
        -o "$build_dir/transpose_map.vvp" \
        "${transpose_rtl[@]}" \
        tests/cocotb/matrix_dma_store_transpose_map_tb.sv
    "${VVP:-vvp}" "$build_dir/transpose_map.vvp"
done

"${IVERILOG:-iverilog}" -g2012 -s matrix_dma_dtcm_store_tb \
    -o "$build_dir/test.vvp" \
    hdl/verilog/matrix/fifo.sv \
    hdl/verilog/matrix/MatrixDmaLoad.sv \
    hdl/verilog/matrix/MatrixDmaStore.sv \
    hdl/verilog/matrix/MatrixReadDataProcess.sv \
    hdl/verilog/matrix/MatrixDma.sv \
    "${transpose_rtl[@]}" \
    tests/cocotb/matrix_dma_dtcm_store_tb.sv
"${VVP:-vvp}" "$build_dir/test.vvp"

"${IVERILOG:-iverilog}" -g2012 -s matrix_dma_store_64rows_tb \
    -o "$build_dir/64rows.vvp" \
    hdl/verilog/matrix/fifo.sv \
    hdl/verilog/matrix/MatrixDmaStore.sv \
    "${transpose_rtl[@]}" \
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
        "${transpose_rtl[@]}" \
        tests/cocotb/matrix_dma_store_throughput_tb.sv
    "${VVP:-vvp}" "$build_dir/throughput.vvp"
done

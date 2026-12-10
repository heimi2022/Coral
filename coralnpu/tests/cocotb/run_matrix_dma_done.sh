#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/matrix_dma_done.XXXXXX")
trap 'rm -rf -- "$build_dir"' EXIT
cd "$repo_dir"

for standalone_store in 1 0; do
  for transpose in 0 1; do
    "${IVERILOG:-iverilog}" -g2012 -s matrix_dma_done_tb \
        "-Pmatrix_dma_done_tb.STANDALONE_STORE=$standalone_store" \
        "-Pmatrix_dma_done_tb.TRANSPOSE=$transpose" \
        -o "$build_dir/test.vvp" \
        hdl/verilog/matrix/fifo.sv \
        hdl/verilog/matrix/MatrixDmaLoad.sv \
        hdl/verilog/matrix/MatrixDmaStore.sv \
        hdl/verilog/matrix/MatrixReadDataProcess.sv \
        hdl/verilog/matrix/MatrixDma.sv \
        hdl/verilog/sram/transpose/*.v hdl/verilog/sram/transpose/*.sv \
        hdl/verilog/matrix/transpose_buffer.sv \
        tests/cocotb/matrix_dma_done_tb.sv
    "${VVP:-vvp}" "$build_dir/test.vvp"
  done
done

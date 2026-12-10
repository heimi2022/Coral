#!/usr/bin/env bash
set -euo pipefail
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/ab_matrix_reg.XXXXXX")
trap 'rm -rf -- "$build_dir"' EXIT
cd "$repo_dir"

for model in functional compiler verilator; do
    defines=()
    if [[ $model == functional ]]; then defines+=(-DARM_UD_MODEL); fi
    if [[ $model == verilator ]]; then defines+=(-DVERILATOR); fi
    printf 'RUN ABMatrixReg SRAM model=%s\n' "$model"
    "${IVERILOG:-iverilog}" -g2012 "${defines[@]}" -s ab_matrix_reg_tb \
        -o "$build_dir/test.vvp" \
        hdl/verilog/matrix/ABMatrixReg.sv \
        hdl/verilog/sram/MatrixReg/Matrix_Reg_64_16B.v \
        hdl/verilog/sram/MatrixReg/Matrix_Reg_64_16B_sim.sv \
        hdl/verilog/sram/MatrixReg/AB_Reg_64_32B.sv \
        tests/cocotb/ab_matrix_reg_tb.sv
    "${VVP:-vvp}" "$build_dir/test.vvp"
done

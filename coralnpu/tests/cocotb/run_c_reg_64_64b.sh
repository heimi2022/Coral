#!/usr/bin/env bash
set -euo pipefail
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/c_reg_64_64b.XXXXXX")
trap 'rm -rf -- "$build_dir"' EXIT
cd "$repo_dir"

for model in functional compiler verilator; do
    for power in off on; do
        defines=()
        if [[ $model == functional ]]; then defines+=(-DARM_UD_MODEL); fi
        if [[ $model == verilator ]]; then defines+=(-DVERILATOR); fi
        if [[ $power == on ]]; then defines+=(-DPOWER_PINS); fi
        printf 'RUN C_Reg_64_64B model=%s power_pins=%s\n' "$model" "$power"
        "${IVERILOG:-iverilog}" -g2012 "${defines[@]}" -s c_reg_64_64b_tb \
            -o "$build_dir/test.vvp" \
            hdl/verilog/sram/MatrixReg/Matrix_Reg_64_16B.v \
            hdl/verilog/sram/MatrixReg/Matrix_Reg_64_16B_sim.sv \
            hdl/verilog/sram/MatrixReg/C_Reg_64_64B.sv \
            tests/cocotb/c_reg_64_64b_tb.sv
        "${VVP:-vvp}" "$build_dir/test.vvp"
    done
done

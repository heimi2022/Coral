#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/matrix_core_dtcm_load.XXXXXX")
trap 'rm -rf -- "$build_dir"' EXIT
cd "$repo_dir"

for model in compiler verilator; do
    defines=(-DARM_UD_MODEL)
    if [[ $model == verilator ]]; then
        defines+=(-DVERILATOR)
    fi
    for base in 10000 50000; do
        printf 'RUN MatrixCore + real DTCM model=%s DTCM_BASE=0x%s\n' "$model" "$base"
        if ! "${IVERILOG:-iverilog}" -g2012 "${defines[@]}" \
            -s matrix_core_dtcm_load_tb \
            "-Pmatrix_core_dtcm_load_tb.DTCM_BASE=20'h$base" \
            -o "$build_dir/test.vvp" \
            hdl/verilog/matrix/*.sv \
            hdl/verilog/sram/MatrixReg/*.v hdl/verilog/sram/MatrixReg/*.sv \
            hdl/verilog/sram/transpose/*.v hdl/verilog/sram/transpose/*.sv \
            hdl/verilog/sram/DTCM/DTCM_1024_16B.v \
            hdl/verilog/sram/DTCM/DTCM_1024_16B_sim.sv \
            hdl/verilog/sram/DTCM/DTCM_1024_64B.sv \
            hdl/verilog/sram/DTCM/DTCM_256KB.sv \
            tests/cocotb/matrix_core_dtcm_load_tb.sv \
            >"$build_dir/compile.log" 2>&1; then
            cat "$build_dir/compile.log" >&2
            exit 1
        fi
        "${VVP:-vvp}" "$build_dir/test.vvp"
    done
done
printf 'PASS all MatrixCore real-DTCM configurations\n'

#!/usr/bin/env bash
set -euo pipefail
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/matrix_core_dtcm_store.XXXXXX")
trap 'rm -rf -- "$build_dir"' EXIT
cd "$repo_dir"

for model in compiler verilator; do
    defines=(-DARM_UD_MODEL)
    if [[ $model == verilator ]]; then defines+=(-DVERILATOR); fi
    for base in 10000 50000; do
      for config in '0 2 35 4' '1 3 3 4' '1 19 17 4094' '1 64 64 12000'; do
        read -r transpose rows cols base_line <<< "$config"
        printf 'RUN MatrixCore Store + real DTCM model=%s base=0x%s transpose=%s shape=%sx%s line=%s\n' \
            "$model" "$base" "$transpose" "$rows" "$cols" "$base_line"
        if ! "${IVERILOG:-iverilog}" -g2012 "${defines[@]}" \
            -s matrix_core_dtcm_store_tb "-Pmatrix_core_dtcm_store_tb.DTCM_BASE=21'h$base" \
            "-Pmatrix_core_dtcm_store_tb.TRANSPOSE=$transpose" \
            "-Pmatrix_core_dtcm_store_tb.ROWS=$rows" \
            "-Pmatrix_core_dtcm_store_tb.COLS=$cols" \
            "-Pmatrix_core_dtcm_store_tb.BASE_LINE=$base_line" \
            -o "$build_dir/test.vvp" hdl/verilog/matrix/*.sv \
            hdl/verilog/sram/MatrixReg/*.v hdl/verilog/sram/MatrixReg/*.sv \
            hdl/verilog/sram/transpose/*.v hdl/verilog/sram/transpose/*.sv \
            hdl/verilog/sram/DTCM/DTCM_1024_16B.v \
            hdl/verilog/sram/DTCM/DTCM_1024_16B_sim.sv \
            hdl/verilog/sram/DTCM/DTCM_1024_64B.sv \
            hdl/verilog/sram/DTCM/sram_4096_16B.v \
            hdl/verilog/sram/DTCM/sram_4096_16B_sim.sv \
            hdl/verilog/sram/DTCM/DTCM_4096_64B.sv \
            hdl/verilog/sram/DTCM/DTCM_1MB.sv \
            tests/cocotb/matrix_core_dtcm_store_tb.sv >"$build_dir/compile.log" 2>&1; then
            cat "$build_dir/compile.log" >&2
            exit 1
        fi
        "${VVP:-vvp}" "$build_dir/test.vvp"
      done
    done
done

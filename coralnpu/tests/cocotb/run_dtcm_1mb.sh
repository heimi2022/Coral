#!/usr/bin/env bash
set -euo pipefail
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/dtcm_1mb.XXXXXX")
trap 'rm -rf -- "$build_dir"' EXIT
cd "$repo_dir"
for model in compiler functional; do
    defines=(-DARM_UD_MODEL)
    if [[ "$model" == functional ]]; then defines+=(-DVERILATOR); fi
    printf 'Testing DTCM 1 MiB model in Icarus: %s\n' "$model"
    "${IVERILOG:-iverilog}" -g2012 "${defines[@]}" -s dtcm_1mb_tb \
        -o "$build_dir/dtcm_1mb_$model.vvp" \
        hdl/verilog/sram/DTCM/sram_4096_16B.v \
        hdl/verilog/sram/DTCM/sram_4096_16B_sim.sv \
        hdl/verilog/sram/DTCM/DTCM_1024_16B.v \
        hdl/verilog/sram/DTCM/DTCM_1024_16B_sim.sv \
        hdl/verilog/sram/DTCM/DTCM_1024_64B.sv \
        hdl/verilog/sram/DTCM/DTCM_4096_64B.sv \
        hdl/verilog/sram/DTCM/DTCM_1MB.sv \
        tests/cocotb/dtcm_1mb_tb.sv
    "${VVP:-vvp}" "$build_dir/dtcm_1mb_$model.vvp"
done

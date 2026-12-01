#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/dtcm_320kb.XXXXXX")
trap 'rm -rf -- "$build_dir"' EXIT
cd "$repo_dir"

for model in compiler verilator; do
    defines=(-DARM_UD_MODEL)
    if [[ "$model" == verilator ]]; then
        defines+=(-DVERILATOR)
    fi
    printf 'Testing DTCM 320 KiB model: %s\n' "$model"
    "${IVERILOG:-iverilog}" -g2012 "${defines[@]}" -s dtcm_320kb_tb \
        -o "$build_dir/dtcm_320kb_$model.vvp" \
        hdl/verilog/sram/DTCM/DTCM_1024_16B.v \
        hdl/verilog/sram/DTCM/DTCM_1024_16B_sim.sv \
        hdl/verilog/sram/DTCM/DTCM_1024_64B.sv \
        hdl/verilog/sram/DTCM/DTCM_256KB.sv \
        hdl/verilog/sram/DTCM/DTCM_320KB.sv \
        tests/cocotb/dtcm_320kb_tb.sv
    "${VVP:-vvp}" "$build_dir/dtcm_320kb_$model.vvp"
done

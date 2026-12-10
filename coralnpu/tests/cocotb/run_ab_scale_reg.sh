#!/usr/bin/env bash
set -euo pipefail
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/ab_scale_reg.XXXXXX")
trap 'rm -rf -- "$build_dir"' EXIT
cd "$repo_dir"

"${IVERILOG:-iverilog}" -g2012 -s ab_scale_reg_tb -o "$build_dir/test.vvp" \
    hdl/verilog/matrix/ABScaleReg.sv tests/cocotb/ab_scale_reg_tb.sv
"${VVP:-vvp}" "$build_dir/test.vvp"

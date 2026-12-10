#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$repo_dir"
artifact_dir=${1:-/tmp/coral_tma_dramsim3_gemm}
mkdir -p "$artifact_dir"
artifact_dir=$(cd -- "$artifact_dir" && pwd)

dram_dir="$repo_dir/hdl/verilog/SIM/dramsim3"
backend=$(realpath -- "${CORAL_DRAMSIM3_BACKEND_LIBRARY:-$dram_dir/lib/libdramsim3.so}")
config=$(realpath -- "$repo_dir/tests/cocotb/CORAL_DDR4_32GBps_interleaved.ini")
test -f "$backend"
test -f "$config"

header_dir="$dram_dir/include"
if [[ -f "$(dirname -- "$backend")/dramsim3.h" ]]; then
    header_dir="$(dirname -- "$backend")"
fi
bridge="$artifact_dir/libcoral_dramsim3.so"
"${CXX:-g++}" -std=c++17 -O2 -fPIC -shared \
    "$repo_dir/tests/cocotb/dramsim3_c_api.cc" -I"$header_dir" \
    "$backend" -Wl,--disable-new-dtags -Wl,-rpath,"$(dirname -- "$backend")" \
    -Wl,-z,defs -ldl -o "$bridge"

export CORAL_DRAMSIM3_LIBRARY="$bridge"
export CORAL_DRAMSIM3_CONFIG="$config"
export CORAL_DRAMSIM3_OUTPUT_DIR="$artifact_dir/dramsim3"
printf 'TMA GEMM DRAMsim3 config: %s\n' "$config"
printf 'DDR peak bandwidth: 32 GB/s shared, TMA AXI width 64B, clock 500 MHz\n'

bazel test //tests/cocotb:matrix_tma_dramsim3_gemm_c_api_tma_dramsim3_gemm \
    --java_runtime_version=remotejdk_11 \
    --strategy=TestRunner=local \
    --test_env="CORAL_DRAMSIM3_LIBRARY=$CORAL_DRAMSIM3_LIBRARY" \
    --test_env="CORAL_DRAMSIM3_CONFIG=$CORAL_DRAMSIM3_CONFIG" \
    --test_env="CORAL_DRAMSIM3_OUTPUT_DIR=$CORAL_DRAMSIM3_OUTPUT_DIR" \
    --nocache_test_results --test_output=streamed --test_timeout=3600 \
    2>&1 | tee "$artifact_dir/bazel_test.log"

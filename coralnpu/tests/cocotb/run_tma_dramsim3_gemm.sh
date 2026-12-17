#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$repo_dir"
artifact_dir=${1:-/tmp/coral_tma_dramsim3_gemm}
case ${2:-64} in
    8) suite=matrix_tma_dramsim3_gemm ;;
    64) suite=matrix_tma_dramsim3_gemm_itcm64 ;;
    *) printf 'ITCM size must be 8 or 64 KiB\n' >&2; exit 2 ;;
esac
test_timeout=3600
case ${3:-128} in
    128) testcase=c_api_tma_dramsim3_gemm ;;
    256|512|1024|1152|1408|1664|1920|2048|2304|2816|3328|3840|4096|4352|4864|5376|5888|6400|6912|7424|7936|8192)
        if [[ ${2:-64} != 64 ]]; then
            printf 'The K=%s test uses the 64 KiB ITCM configuration\n' "$3" >&2
            exit 2
        fi
        testcase=c_api_tma_dramsim3_gemm_k$3
        if (( $3 > 2048 )); then
            test_timeout=$((3600 * $3 / 2048))
        fi
        ;;
    *) printf '%s\n' 'GEMM K must be 128, 256, 512, 1024, 1152, 1408, 1664, 1920, 2048, 2304, 2816, 3328, 3840, 4096,' \
        '4352, 4864, 5376, 5888, 6400, 6912, 7424, 7936, or 8192' >&2; exit 2 ;;
esac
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

bazel test "//tests/cocotb:${suite}_${testcase}" \
    --java_runtime_version=remotejdk_11 \
    --strategy=TestRunner=local \
    --test_env="CORAL_DRAMSIM3_LIBRARY=$CORAL_DRAMSIM3_LIBRARY" \
    --test_env="CORAL_DRAMSIM3_CONFIG=$CORAL_DRAMSIM3_CONFIG" \
    --test_env="CORAL_DRAMSIM3_OUTPUT_DIR=$CORAL_DRAMSIM3_OUTPUT_DIR" \
    --nocache_test_results --test_output=streamed --test_timeout="$test_timeout" \
    2>&1 | tee "$artifact_dir/bazel_test.log"

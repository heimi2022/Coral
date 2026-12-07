#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."
tma_top_test_dir=$(mktemp -d "${TMPDIR:-/tmp}/tma-top.XXXXXX")
trap 'rm -rf -- "$tma_top_test_dir"' EXIT

"${CXX:-c++}" -std=c++17 -Iinclude tests/toolchain/coral_tma_descriptor_test.cc \
    -o "$tma_top_test_dir/descriptor_test"
"$tma_top_test_dir/descriptor_test" "$tma_top_test_dir/descriptors.hex"

run_case() {
    local module=$1
    shift
    iverilog -g2012 -s "$module" "$@" -o "$tma_top_test_dir/test.vvp" \
        "tests/cocotb/$module.sv" hdl/verilog/utils/TMA.sv \
        hdl/verilog/utils/TMALoad.sv hdl/verilog/utils/TMAStore.sv \
        hdl/verilog/utils/AxiReadBurstCtrl.sv hdl/verilog/matrix/fifo.sv
    vvp "$tma_top_test_dir/test.vvp" "+descriptors=$tma_top_test_dir/descriptors.hex"
}

run_case tma_command_queue_tb
run_case tma_command_queue_tb -P tma_command_queue_tb.CMD_QUEUE_DEPTH=1
run_case tma_command_queue_tb -P tma_command_queue_tb.CMD_QUEUE_DEPTH=3 \
    -P tma_command_queue_tb.ROB_AGE_W=9 -P tma_command_queue_tb.DTCM_BASE=131072
run_case tma_load_top_tb
run_case tma_top_tb
run_case tma_top_tb -P tma_top_tb.CMD_QUEUE_DEPTH=1
run_case tma_top_tb -P tma_top_tb.ROB_AGE_W=9 -P tma_top_tb.DTCM_BASE=131072

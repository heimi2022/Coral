#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."
tma_store_test_dir=$(mktemp -d "${TMPDIR:-/tmp}/tma-store.XXXXXX")
trap 'rm -rf -- "$tma_store_test_dir"' EXIT

run_case() {
    local case_name=$1
    shift
    local parameter_args=()
    local parameter
    for parameter in "$@"; do
        parameter_args+=(-P "tma_store_stress_tb.$parameter")
    done
    printf '%s\n' "TMAStore: $case_name"
    iverilog -g2012 -s tma_store_stress_tb "${parameter_args[@]}" \
        -o "$tma_store_test_dir/test.vvp" \
        tests/cocotb/tma_store_stress_tb.sv \
        hdl/verilog/utils/TMAStore.sv hdl/verilog/matrix/fifo.sv
    vvp "$tma_store_test_dir/test.vvp"
}

run_case single_block ROWS=1 ROW_BLOCKS=1 DDR_LINE=64 STALL_MODE=0
run_case continuous_full_page ROWS=1 ROW_BLOCKS=64 DDR_LINE=64 STALL_MODE=0 \
    CHECK_W_CONTINUOUS=1
run_case full_page ROWS=1 ROW_BLOCKS=64 DDR_LINE=64
run_case page_plus_one ROWS=1 ROW_BLOCKS=65 DDR_LINE=64
run_case four_outstanding ROWS=2 ROW_BLOCKS=4 HOLD_B=1
run_case multi_page_max_row_blocks HOLD_B=1
run_case long_w_backpressure ROW_BLOCKS=65 STALL_MODE=2 HOLD_B=1
run_case no_stalls STALL_MODE=0
run_case early_b_before_final_aw ROWS=8 ROW_BLOCKS=1 DDR_STRIDE=1 \
    DTCM_STRIDE=1 PAUSE_AW=1
run_case simultaneous_aw_b ROWS=8 ROW_BLOCKS=1 DDR_STRIDE=1 \
    DTCM_STRIDE=1 ALIGN_AW_B=1
run_case max_rows ROWS=1023 ROW_BLOCKS=1 DDR_STRIDE=1 DTCM_STRIDE=1 STALL_MODE=0
run_case high_dtcm_address ROWS=2 ROW_BLOCKS=32 DTCM_LINE=32704 DTCM_STRIDE=32
run_case top_ddr_page ROWS=1 ROW_BLOCKS=64 DDR_LINE=67108800
run_case first_b_error FAULT_INDEX=0
run_case middle_b_error FAULT_INDEX=7 STALL_MODE=2
run_case final_b_error FAULT_INDEX=14

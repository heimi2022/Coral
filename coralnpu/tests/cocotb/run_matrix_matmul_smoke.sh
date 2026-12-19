#!/usr/bin/env bash
set -euo pipefail
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$repo_dir"
bazel test \
    //tests/cocotb:matrix_cpu_dma_matrix_cfg_overlap \
    //tests/cocotb:matrix_cpu_dma_matrix_cfg_overlap_backpressure \
    //tests/cocotb:matrix_cpu_dma_matrix_cfg_overlap_n_boundary \
    --test_output=errors --nocache_test_results "$@"

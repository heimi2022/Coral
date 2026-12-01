#!/usr/bin/env bash
set -euo pipefail
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$repo_dir"
bash tests/cocotb/run_matrix_dma_done.sh
bash tests/cocotb/run_matrix_dma_dtcm_load.sh "$@"
bash tests/cocotb/run_matrix_core_dtcm_load.sh
bash tests/cocotb/run_matrix_dma_dtcm_store.sh
bash tests/cocotb/run_matrix_core_dtcm_store.sh

#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
# Keep the existing test entry point after replacing AXI LOAD with DTCM.
exec bash "$repo_dir/tests/cocotb/run_matrix_dma_dtcm_load.sh" "$@"

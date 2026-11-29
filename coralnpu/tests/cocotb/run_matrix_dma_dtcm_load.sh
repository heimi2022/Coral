#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
iverilog_bin=${IVERILOG:-iverilog}
vvp_bin=${VVP:-vvp}
bases=(0x10000 0x50000)
seeds=(1 12648430)

usage() {
    printf 'Usage: %s [--dtcm-base 0x10000] [--seed 1]\n' "${0##*/}"
    printf 'Defaults: both bases 0x10000/0x50000, each with seeds 1/12648430.\n'
}

while (($#)); do
    case "$1" in
        --dtcm-base|--seed)
            option=$1
            if (($# < 2)) || [[ ! $2 =~ ^(0[xX][0-9a-fA-F]+|[0-9]+)$ ]]; then
                printf 'Expected an unsigned decimal or hex value after %s\n' "$option" >&2
                exit 2
            fi
            if [[ $2 == 0[xX]* ]]; then
                value=$((16#${2:2}))
            else
                value=$((10#$2))
            fi
            if [[ $option == --dtcm-base ]]; then
                if ((value < 0 || value > 0xc0000)); then
                    printf 'DTCM base must leave 256KB inside the 20-bit address map.\n' >&2
                    exit 2
                fi
                bases=("$value")
            else
                if ((value < 1 || value > 0x7fffffff)); then
                    printf 'Seed must be in 1..2147483647.\n' >&2
                    exit 2
                fi
                seeds=("$value")
            fi
            shift 2
            ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done

command -v "$iverilog_bin" >/dev/null
command -v "$vvp_bin" >/dev/null
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/matrix_dma_dtcm_load.XXXXXX")
trap 'rm -rf -- "$build_dir"' EXIT
cd "$repo_dir"

# Compile only the new DTCM load and its local FIFO dependency. No AXI tests
# or AXI controller sources participate in this regression.
for base in "${bases[@]}"; do
    base_hex=$(printf '%05x' "$base")
    printf 'COMPILE MatrixDmaLoad DTCM_BASE=0x%s\n' "$base_hex"
    "$iverilog_bin" -g2012 -s matrix_dma_dtcm_load_tb \
        "-Pmatrix_dma_dtcm_load_tb.DTCM_BASE=20'h${base_hex}" \
        -o "$build_dir/load_dtcm_$base_hex.vvp" \
        hdl/verilog/matrix/fifo.sv \
        hdl/verilog/matrix/MatrixDmaLoad.sv \
        tests/cocotb/matrix_dma_dtcm_load_tb.sv
    for seed in "${seeds[@]}"; do
        printf 'RUN MatrixDmaLoad DTCM_BASE=0x%s seed=%s\n' "$base_hex" "$seed"
        "$vvp_bin" "$build_dir/load_dtcm_$base_hex.vvp" "+SEED=$seed"
    done
done
printf 'PASS all MatrixDmaLoad DTCM configurations\n'

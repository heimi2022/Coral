#!/usr/bin/env bash
# Keep generation, model compilation and simulation separate on small WSL hosts.
set -euo pipefail
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$repo_dir"
tma_build_pid=""
trap 'if [[ -n "$tma_build_pid" ]]; then kill -INT -- "-$tma_build_pid" 2>/dev/null || true; fi' EXIT

guarded_bazel() {
    local available_kib swap_free_kib swap_total_kib status=0
    setsid bazel --batch --host_jvm_args=-Xmx512m "$@" \
        --java_runtime_version=remotejdk_11 --tool_java_runtime_version=remotejdk_11 \
        --jobs=1 --worker_max_instances=1 --strategy=Scalac=local --strategy=Javac=local &
    tma_build_pid=$!
    while kill -0 "$tma_build_pid" 2>/dev/null; do
        read -r available_kib swap_free_kib swap_total_kib < <(
            awk '/^MemAvailable:/ {a=$2} /^SwapFree:/ {f=$2} /^SwapTotal:/ {t=$2} END {print a,f,t}' /proc/meminfo
        )
        if ((available_kib < 524288 || (available_kib < 921600 && swap_total_kib - swap_free_kib > 1048576))); then
            printf 'Stopping TMA build: available=%s MiB, swap used=%s MiB\n' \
                "$((available_kib / 1024))" "$(((swap_total_kib - swap_free_kib) / 1024))" >&2
            kill -INT -- "-$tma_build_pid" 2>/dev/null || true
            wait "$tma_build_pid" || true
            tma_build_pid=""
            return 75
        fi
        sleep 5
    done
    wait "$tma_build_pid" || status=$?
    tma_build_pid=""
    return "$status"
}

testcases=(cpu_load_and_dependencies cpu_load_ignores_rresp cpu_store_and_dependencies
    cpu_store_ignores_bresp cpu_load_store_round_trip)
if (($#)); then testcases=("$@"); fi
targets=()
for testcase in "${testcases[@]}"; do
    targets+=("//tests/cocotb:tma_system_${testcase}")
done
# Cocotb consumes its model in Bazel's execution configuration. Build the test
# targets directly to avoid first compiling a second model in target configuration.
# With one job, RTL generation finishes before the dependent model compilation.
guarded_bazel build "${targets[@]}"
for target in "${targets[@]}"; do
    guarded_bazel test "$target" \
        --local_test_jobs=1 --test_output=errors --test_timeout=1800
done

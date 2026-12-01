#!/usr/bin/env bash
set -euo pipefail
repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$repo_dir"
artifact_dir=${1:-/tmp/coral_matrix_gemm_dtcm}
target=matrix_dtcm_gemm_c_api_dtcm_gemm
started_ns=$(date +%s%N)
bazel test "//tests/cocotb:$target" --jobs=4 --test_output=streamed \
    --nocache_test_results --test_timeout=1800
testlogs_dir=$(bazel info bazel-testlogs)
python3 - "$testlogs_dir/tests/cocotb/$target" "$artifact_dir" "$started_ns" <<'PY'
import json
from pathlib import Path
import shutil
import sys
import zipfile

source, destination = map(Path, sys.argv[1:3])
started_ns = int(sys.argv[3])
log = source / "test.log"
if not log.is_file() or log.stat().st_mtime_ns < started_ns:
    raise SystemExit("No fresh test log; refusing to use old performance data")
destination.mkdir(parents=True, exist_ok=True)
shutil.copyfile(log, destination / "test.log")
archive = source / "test.outputs" / "outputs.zip"
if archive.is_file() and archive.stat().st_mtime_ns >= started_ns:
    with zipfile.ZipFile(archive) as outputs:
        data = outputs.read("gemm_metrics.json")
        if "gemm_profile.json" in outputs.namelist():
            (destination / "gemm_profile.json").write_bytes(outputs.read("gemm_profile.json"))
else:
    metrics = source / "test.outputs" / "gemm_metrics.json"
    if not metrics.is_file() or metrics.stat().st_mtime_ns < started_ns:
        raise SystemExit("No fresh GEMM metrics")
    data = metrics.read_bytes()
    profile = source / "test.outputs" / "gemm_profile.json"
    if profile.is_file() and profile.stat().st_mtime_ns >= started_ns:
        shutil.copyfile(profile, destination / "gemm_profile.json")
metrics = json.loads(data)
if not metrics["verified"] or metrics["memory"]["model"] != "real_dtcm":
    raise SystemExit("Expected functionally verified real-DTCM results")
(destination / "gemm_metrics.json").write_bytes(data)
print(f"GEMM M/K/N: {metrics['m']}/{metrics['k']}/{metrics['n']}")
print(f"Launch-to-halt cycles: {metrics['elapsed_cycles']}")
print(f"Logical MACs/cycle: {metrics['logical_macs_per_cycle']:.3f}")
print(f"Utilization relative to 1024 MAC/cycle: {metrics['utilization_percent']:.2f}%")
print(f"Artifacts: {destination.resolve()}")
PY

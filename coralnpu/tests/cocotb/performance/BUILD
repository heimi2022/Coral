load("//rules:coco_tb.bzl", "verilator_cocotb_model")
load("//tests/cocotb:build_defs.bzl", "VERILATOR_BUILD_ARGS")

package(default_visibility = ["//tests/cocotb:__pkg__"])

exports_files(["matrix_dtcm_gemm.vlt.tpl"])

# Keep the full CPU configuration, without waveform instrumentation.
verilator_cocotb_model(
    name = "matrix_dtcm_gemm_model",
    trace = False,
    make_args = ["OPT_FAST=-O0"],
    # Keep nested compilation serial on memory-limited WSL hosts.
    make_jobs = 1,
    cflags = [flag for flag in VERILATOR_BUILD_ARGS if flag != "-DZVE32F_ON"] + ["-Wno-fatal"],
    hdl_toplevel = "MatrixCoreMiniAxi",
    verilog_source = "//hdl/chisel/src/coralnpu:MatrixCoreMiniAxi.sv",
    vlt_tpl = "matrix_dtcm_gemm.vlt.tpl",
)

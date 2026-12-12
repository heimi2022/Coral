cc_library(
    name = "coral_matrix_gemm_ddr",
    srcs = ["coral_matrix_gemm_ddr.cpp"],
    hdrs = ["coral_matrix_gemm_ddr.h"],
    deps = [
        "//include:coral_matrix_gemm",
        "//include:coral_tma",
    ],
    target_compatible_with = ["//platforms/cpu:coralnpu_v2"],
    visibility = ["//visibility:public"],
)

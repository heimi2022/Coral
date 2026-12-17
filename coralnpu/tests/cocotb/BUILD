# Copyright 2025 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

load("@coralnpu_hw//third_party/python:requirements.bzl", "requirement")
load("@rules_pkg//:pkg.bzl", "pkg_zip")
load("//rules:coco_tb.bzl", "cocotb_test_suite", "verilator_cocotb_model")
load("//rules:coralnpu_v2.bzl", "coralnpu_v2_binary")
load("//rules:utils.bzl", "template_rule")
load(
    "//tests/cocotb:build_defs.bzl",
    "VCS_BUILD_ARGS",
    "VCS_DEFINES",
    "VCS_TEST_ARGS",
    "VERILATOR_BUILD_ARGS",
)
load("//tests/cocotb:wfi_targets.bzl", "get_wfi_slot_targets")

package(default_visibility = ["//visibility:public"])

COCOTB_TEST_BINARY_TARGETS = glob(["**/*.elf"]) + glob(["**/*.o"]) + [
    ":align_test.elf",
    ":frm_test.elf",
    ":float_csr_interlock_test.elf",
    ":finish_txn_before_halt.elf",
    ":stress_test.elf",
    ":unreachable_prefetch_fault.elf",
    ":vector_store_fault.elf",
    ":wfi_slot_0.elf",
    ":wfi_slot_1.elf",
    ":wfi_slot_2.elf",
    ":wfi_slot_3.elf",
    "//tests/cocotb/coralnpu_isa:coralnpu_isa_tests",
    "//tests/cocotb/exceptions:elf_files",
    "//third_party/riscv-tests:all_files",
]

verilator_cocotb_model(
    name = "core_mini_axi_model",
    trace = False,
    cflags = VERILATOR_BUILD_ARGS + ["-Wno-fatal"],
    hdl_toplevel = "CoreMiniAxi",
    verilog_source = "//hdl/chisel/src/coralnpu:CoreMiniAxi.sv",
)

verilator_cocotb_model(
    name = "rvv_core_mini_axi_model",
    trace = False,
    # Compiler SRAM models carry their own timescale and source formatting.
    cflags = VERILATOR_BUILD_ARGS + ["-Wno-TIMESCALEMOD", "-Wno-MISINDENT"],
    hdl_toplevel = "RvvCoreMiniAxi",
    verilog_source = "//hdl/chisel/src/coralnpu:RvvCoreMiniAxi.sv",
)

# BEGIN_TESTCASES_FOR_core_mini_axi_sim_cocotb
CORE_MINI_AXI_SIM_TESTCASES = [
    ("core_mini_axi_basic_write_read_memory", "large"),
    "core_mini_axi_run_wfi_in_all_slots",
    "core_mini_axi_slow_bready",
    "core_mini_axi_write_read_memory_stress_test",
    "core_mini_axi_master_write_alignment",
    "core_mini_axi_finish_txn_before_halt_test",
    "core_mini_axi_riscv_tests",
    "core_mini_axi_riscv_dv",
    "core_mini_axi_csr_test",
    "core_mini_axi_exceptions_test",
    "core_mini_axi_coralnpu_isa_test",
    ("core_mini_axi_rand_instr_test", "large"),
    ("core_mini_axi_burst_types_test", "large"),
    "core_mini_axi_float_csr_test",
    "unreachable_prefetch_fault",
    "core_mini_axi_frm_test",
]
# END_TESTCASES_FOR_core_mini_axi_sim_cocotb

# BEGIN_TESTCASES_FOR_rvv_core_mini_axi_sim_cocotb
RVV_CORE_MINI_AXI_SIM_TESTCASES = [
    ("core_mini_axi_basic_write_read_memory", "enormous"),
    "core_mini_axi_run_wfi_in_all_slots",
    "core_mini_axi_slow_bready",
    "core_mini_axi_write_read_memory_stress_test",
    "core_mini_axi_master_write_alignment",
    "core_mini_axi_finish_txn_before_halt_test",
    "core_mini_axi_riscv_tests",
    "core_mini_axi_riscv_dv",
    ("core_mini_axi_csr_test", "large"),
    "core_mini_axi_exceptions_test",
    "rvv_exceptions_test",
    "core_mini_axi_coralnpu_isa_test",
    ("core_mini_axi_rand_instr_test", "large"),
    ("core_mini_axi_burst_types_test", "large"),
    "core_mini_axi_float_csr_test",
    "unreachable_prefetch_fault",
    "core_mini_axi_frm_test",
]
# END_TESTCASES_FOR_rvv_core_mini_axi_sim_cocotb

CORE_MINI_AXI_SIM_COMMON_TEST_KWARGS = {
   "waves": False,
    "seed": "42",
    "test_module": ["core_mini_axi_sim.py"],
    "deps": [
        "//coralnpu_test_utils:core_mini_axi_sim_interface",
        "//coralnpu_test_utils:sim_test_fixture",
        requirement("tqdm"),
        "@bazel_tools//tools/python/runfiles",
    ],
    "data": COCOTB_TEST_BINARY_TARGETS,
    "size": "enormous",
}

template_rule(
    cocotb_test_suite,
    {
        "core_mini_axi_sim_cocotb": {
            "tests_kwargs": dict(
                CORE_MINI_AXI_SIM_COMMON_TEST_KWARGS,
                hdl_toplevel = "CoreMiniAxi",
                default_testcase_size = "medium",
                size = "enormous",
            ),
            "vcs_verilog_sources": ["//hdl/chisel/src/coralnpu:core_mini_axi_cc_library_verilog"],
            "verilator_model": ":core_mini_axi_model",
            "testcases": CORE_MINI_AXI_SIM_TESTCASES,
            "testcases_vname": "CORE_MINI_AXI_SIM_TESTCASES",
        },
        "rvv_core_mini_axi_sim_cocotb": {
            "tests_kwargs": dict(
                CORE_MINI_AXI_SIM_COMMON_TEST_KWARGS,
                hdl_toplevel = "RvvCoreMiniAxi",
                default_testcase_size = "medium",
                size = "enormous",
            ),
            "vcs_verilog_sources": ["//hdl/chisel/src/coralnpu:rvv_core_mini_axi_cc_library_verilog"],
            "verilator_model": ":rvv_core_mini_axi_model",
            "testcases": RVV_CORE_MINI_AXI_SIM_TESTCASES,
            "testcases_vname": "RVV_CORE_MINI_AXI_SIM_TESTCASES",
        },
    },
    simulators = [
        "verilator",
        "vcs",
    ],
    vcs_build_args = VCS_BUILD_ARGS,
    vcs_data = COCOTB_TEST_BINARY_TARGETS + [
        ":coverage_exclude.cfg",
        ":xprop.cfg"
    ],
    vcs_defines = VCS_DEFINES,
    vcs_test_args = VCS_TEST_ARGS,
)

# BEGIN_TESTCASES_FOR_core_mini_axi_debug_cocotb
CORE_MINI_AXI_DEBUG_TESTCASES = [
    "core_mini_axi_debug_gdbserver",
    "core_mini_axi_debug_dmactive",
    "core_mini_axi_debug_probe_impl",
    "core_mini_axi_debug_ndmreset",
    "core_mini_axi_debug_halt_resume",
    "core_mini_axi_debug_hartsel",
    "core_mini_axi_debug_abstract_access_registers",
    "core_mini_axi_debug_abstract_access_nonexistent_register",
    "core_mini_axi_debug_single_step",
    "core_mini_axi_debug_breakpoint",
    "core_mini_axi_debug_scalar_registers",
]
# END_TESTCASES_FOR_core_mini_axi_debug_cocotb

# BEGIN_TESTCASES_FOR_rvv_assembly_cocotb_test
verilator_cocotb_model(
    name = "rvv_zve32x_smoke_model",
    trace = False,
    cflags = [flag for flag in VERILATOR_BUILD_ARGS if flag != "-DZVE32F_ON"],
    hdl_toplevel = "RvvCoreMiniAxi",
    verilog_source = "//hdl/chisel/src/coralnpu:RvvCoreMiniAxi.sv",
)

cocotb_test_suite(
    name = "rvv_zve32x_smoke",
    simulators = ["verilator"],
    testcases = ["core_mini_rvv_add"],
    verilator_model = ":rvv_zve32x_smoke_model",
    tests_kwargs = {
        "hdl_toplevel": "RvvCoreMiniAxi",
        "waves": False,
        "seed": "42",
        "test_module": ["rvv_assembly_cocotb_test.py"],
        "deps": [
            "//coralnpu_test_utils:core_mini_axi_sim_interface",
            "//coralnpu_test_utils:rvv_type_util",
            "//coralnpu_test_utils:sim_test_fixture",
            "@bazel_tools//tools/python/runfiles",
            requirement("tqdm"),
        ],
        "data": ["//tests/cocotb/rvv:rvv_add.elf"],
        "size": "large",
    },
)

genrule(
    name = "matmul_tiling_standalone_rtl",
    srcs = [
        "//hdl/verilog/matrix:fifo.sv",
        "//hdl/verilog/matrix:matmul_tiling.sv",
    ],
    outs = ["matmul_tiling_standalone.sv"],
    cmd = "cat $(SRCS) > $@",
)

verilator_cocotb_model(
    name = "matmul_tiling_standalone_model",
    trace = False,
    cflags = ["-Wno-fatal", "--public-flat-rw"],
    hdl_toplevel = "matmul_tiling",
    verilog_source = ":matmul_tiling_standalone_rtl",
)

cocotb_test_suite(
    name = "matmul_tiling_backpressure",
    simulators = ["verilator"],
    testcases = [
        "act_fifo_full",
        "weight_fifo_full",
        "single_last_block_full",
    ],
    verilator_model = ":matmul_tiling_standalone_model",
    tests_kwargs = {
        "hdl_toplevel": "matmul_tiling",
        "waves": False,
        "test_module": ["matmul_tiling_backpressure_test.py"],
    },
)

verilator_cocotb_model(
    name = "matrix_cpu_dma_model",
    trace = True,
    # Favor build time and memory over host simulation speed for this large model.
    make_args = ["OPT_FAST=-O0"],
    make_jobs = 4,
    cflags = [flag for flag in VERILATOR_BUILD_ARGS if flag != "-DZVE32F_ON"] + ["-Wno-fatal"],
    hdl_toplevel = "MatrixCoreMiniAxi",
    verilog_source = "//hdl/chisel/src/coralnpu:MatrixCoreMiniAxi.sv",
)

genrule(
    name = "pe_ctrl_standalone_rtl",
    srcs = [
        "//hdl/verilog/matrix:fifo.sv",
        "//hdl/verilog/matrix:DW01_add.sv",
        "//hdl/verilog/matrix:FPPA.sv",
        "//hdl/verilog/matrix:accumulaters.sv",
        "//hdl/verilog/matrix:pe_ws.sv",
        "//hdl/verilog/matrix:pe_array.sv",
        "//hdl/verilog/matrix:matmul_tiling.sv",
        "//hdl/verilog/matrix:pe_ctrl.sv",
    ],
    outs = ["PeCtrlStandalone.sv"],
    cmd = "cat $(SRCS) > $@",
)

verilator_cocotb_model(
    name = "pe_ctrl_standalone_model",
    trace = False,
    cflags = VERILATOR_BUILD_ARGS + ["-Wno-fatal", "--public-flat-rw"],
    hdl_toplevel = "pe_ctrl",
    verilog_source = ":pe_ctrl_standalone_rtl",
)

cocotb_test_suite(
    name = "pe_ctrl_standalone",
    simulators = ["verilator"],
    testcases = [
        "pe_ctrl_m64_n3_k64_ideal_c",
        "pe_ctrl_m64_n3_k64_c_bank_conflict_free",
        "pe_ctrl_m1_n1_k64_c_dependency",
        "pe_ctrl_m64_n33_k64_debug",
        "pe_ctrl_stream_weight_prefetch_early",
        "pe_ctrl_stream_weight_prefetch_last_row",
        "pe_ctrl_stream_weight_prefetch_weight_wait",
        "pe_ctrl_stream_weight_prefetch_bank_wait",
        "pe_ctrl_same_cycle_c_zero_release",
    ],
    verilator_model = ":pe_ctrl_standalone_model",
    tests_kwargs = {
        "hdl_toplevel": "pe_ctrl",
        "waves": False,
        "seed": "42",
        "test_module": ["pe_ctrl_standalone_test.py"],
        "size": "medium",
    },
)

cocotb_test_suite(
    name = "matrix_cpu_dma",
    simulators = [
        "verilator",
        "vcs",
    ],
    testcases = [
        "c_load_store", "c_load_store_backpressure",
        "c_mzero_store", "c_mzero_store_backpressure",
        "c_api_elf_c_load_store",
        "c_api_elf_matmul",
        "c_api_elf_gemm",
        "matmul_mx_k32", "matmul_mx_k64", "matmul_mx_accumulate",
        "matmul_mx_m33_c2", "matmul_mx_n33_c3", "matmul_mx_m64_n33_k64",
        "matmul_mx_m64_n33_k32", "matmul_mx_m64_n3_k32", "matmul_mx_m64_n3_k64",
        "matmul_mx_m64_n33_k64_no_stall",
        "matmul_mx_m1_n33_k64", "matmul_mx_m32_n33_k64",
        "matmul_mx_m31_n33_k64_no_stall", "matmul_mx_m3_n33_k64_accumulate",
        "matmul_mx_m2_n64_k64_no_stall", "matmul_mx_m63_n32_k64",
        "matmul_mx_m64_n64_k64",
        "matmul_mx_scalar_rvv_high_load",
        "matrix_cfg_overlap", "matrix_cfg_overlap_backpressure",
        "matrix_cfg_overlap_n_boundary",
    ],
    verilator_model = ":matrix_cpu_dma_model",
    tests_kwargs = {
        "hdl_toplevel": "MatrixCoreMiniAxi",
        "waves": True,
        "seed": "42",
        "test_module": ["matrix_cpu_dma_test.py"],
        "deps": ["//coralnpu_test_utils:core_mini_axi_sim_interface"],
        "data": [":matrix_c_api_dma_program", ":matrix_c_api_matmul_program",
                 ":matrix_c_api_gemm_program"],
        "size": "large",
    },
    vcs_build_args = VCS_BUILD_ARGS,
    vcs_data = [
        ":matrix_c_api_dma_program",
        ":matrix_c_api_matmul_program",
        ":matrix_c_api_gemm_program",
        ":coverage_exclude.cfg",
        ":xprop.cfg",
    ],
    vcs_defines = VCS_DEFINES,
    vcs_test_args = VCS_TEST_ARGS,
    vcs_verilog_sources = [
        "//hdl/chisel/src/coralnpu:matrix_core_axi_cc_library_verilog",
    ],
)

cocotb_test_suite(
    name = "matrix_cpu_dma_multicreg",
    simulators = [
        "verilator",
        "vcs",
    ],
    testcases = [
        "c_api_elf_multicreg_gemm",
        "c_api_elf_multicreg_smoke",
        "c_api_elf_multicreg_tail",
        "c_api_elf_multicreg_n65",
        "c_api_elf_multicreg_n129",
        "c_api_elf_multicreg_n255",
        "c_api_elf_multicreg_n257",
        "c_api_elf_multicreg_m65_n257_k128",
        "c_api_elf_multicreg_m65_n257_k128_backpressure",
    ],
    verilator_model = "//tests/cocotb/functional:matrix_cpu_dma_model",
    tests_kwargs = {
        "hdl_toplevel": "MatrixCoreMiniAxi",
        "waves": False,
        "seed": "42",
        "test_module": ["matrix_cpu_dma_test.py"],
        "deps": ["//coralnpu_test_utils:core_mini_axi_sim_interface"],
        "data": [":matrix_c_api_multicreg_gemm_program",
                 ":matrix_c_api_multicreg_smoke_program",
                 ":matrix_c_api_multicreg_tail_program",
                 ":matrix_c_api_multicreg_n65_program",
                 ":matrix_c_api_multicreg_n129_program",
                 ":matrix_c_api_multicreg_n255_program",
                 ":matrix_c_api_multicreg_n257_program",
                 ":matrix_c_api_multicreg_m65_n257_k128_program"],
        "size": "large",
    },
    vcs_build_args = VCS_BUILD_ARGS,
    vcs_data = [
        ":matrix_c_api_multicreg_gemm_program",
        ":matrix_c_api_multicreg_smoke_program",
        ":matrix_c_api_multicreg_tail_program",
        ":matrix_c_api_multicreg_n65_program",
        ":matrix_c_api_multicreg_n129_program",
        ":matrix_c_api_multicreg_n255_program",
        ":matrix_c_api_multicreg_n257_program",
        ":matrix_c_api_multicreg_m65_n257_k128_program",
        ":coverage_exclude.cfg",
        ":xprop.cfg",
    ],
    vcs_defines = VCS_DEFINES,
    vcs_test_args = VCS_TEST_ARGS,
    vcs_verilog_sources = [
        "//hdl/chisel/src/coralnpu:matrix_core_axi_cc_library_verilog",
    ],
)

cocotb_test_suite(
    name = "matrix_cpu_dma_gemm_wave",
    simulators = ["verilator"],
    testcases = ["c_api_elf_multicreg_gemm"],
    verilator_model = ":matrix_cpu_dma_model",
    tests_kwargs = {
        "hdl_toplevel": "MatrixCoreMiniAxi",
        "waves": True,
        "test_args": [
            "--trace-file",
            "$TEST_UNDECLARED_OUTPUTS_DIR/gemm_m512_n512_k128.vcd",
        ],
        "seed": "42",
        "test_module": ["matrix_cpu_dma_test.py"],
        "deps": ["//coralnpu_test_utils:core_mini_axi_sim_interface"],
        "data": [":matrix_c_api_multicreg_gemm_program"],
        "size": "large",
    },
)

cocotb_test_suite(
    name = "matrix_cpu_dma_gemm_packed_b",
    simulators = ["verilator"],
    testcases = ["c_api_elf_multicreg_gemm_packed_b"],
    verilator_model = ":matrix_cpu_dma_model",
    tests_kwargs = {
        "hdl_toplevel": "MatrixCoreMiniAxi",
        "waves": False,
        "seed": "42",
        "test_module": ["matrix_cpu_dma_test.py"],
        "deps": ["//coralnpu_test_utils:core_mini_axi_sim_interface"],
        "data": [":matrix_c_api_multicreg_gemm_packed_b_program"],
        "size": "large",
    },
)

cocotb_test_suite(
    name = "matrix_cpu_dma_gemm_packed_b_wave",
    simulators = ["verilator"],
    testcases = ["c_api_elf_multicreg_gemm_packed_b"],
    verilator_model = ":matrix_cpu_dma_model",
    tests_kwargs = {
        "hdl_toplevel": "MatrixCoreMiniAxi",
        "waves": True,
        "test_args": [
            "--trace-file",
            "$TEST_UNDECLARED_OUTPUTS_DIR/gemm_m512_n512_k128.vcd",
        ],
        "seed": "42",
        "test_module": ["matrix_cpu_dma_test.py"],
        "deps": ["//coralnpu_test_utils:core_mini_axi_sim_interface"],
        "data": [":matrix_c_api_multicreg_gemm_packed_b_program"],
        "size": "large",
    },
)

cocotb_test_suite(
    name = "matrix_cpu_dma_external_rv32",
    simulators = [
        "verilator",
        "vcs",
    ],
    testcases = [
        "c_api_external_rv32_elf_matmul",
        "c_api_external_rv32_elf_rvv_matmul",
    ],
    verilator_model = ":matrix_cpu_dma_model",
    tests_kwargs = {
        "hdl_toplevel": "MatrixCoreMiniAxi",
        "waves": True,
        "seed": "42",
        "test_module": ["matrix_cpu_dma_test.py"],
        "deps": ["//coralnpu_test_utils:core_mini_axi_sim_interface"],
        "size": "large",
    },
    vcs_build_args = VCS_BUILD_ARGS,
    vcs_data = [
        ":coverage_exclude.cfg",
        ":xprop.cfg",
    ],
    vcs_defines = VCS_DEFINES,
    vcs_test_args = VCS_TEST_ARGS,
    vcs_verilog_sources = [
        "//hdl/chisel/src/coralnpu:matrix_core_axi_cc_library_verilog",
    ],
)

coralnpu_v2_binary(
    name = "matrix_c_api_dma_program",
    srcs = ["matrix_c_api_dma_program.cc"],
    hdrs = ["//include:coral_matrix.h"],
)

coralnpu_v2_binary(
    name = "matrix_c_api_matmul_program",
    srcs = ["matrix_c_api_matmul_program.cc"],
    hdrs = ["//include:coral_matrix.h"],
)

coralnpu_v2_binary(
    name = "matrix_c_api_gemm_program",
    srcs = ["matrix_c_api_gemm_program.cc"],
    hdrs = ["//include:coral_matrix.h"],
)

cocotb_test_suite(
    name = "matrix_dtcm_gemm",
    simulators = ["verilator"],
    testcases = ["c_api_dtcm_gemm", "c_api_dtcm_gemm_high", "c_api_dtcm_stct"],
    verilator_model = "//tests/cocotb/performance:matrix_dtcm_gemm_model",
    tests_kwargs = {
        "hdl_toplevel": "MatrixCoreMiniAxi",
        "waves": False,
        "seed": "42",
        "test_module": ["matrix_dtcm_gemm_test.py"],
        "deps": ["//coralnpu_test_utils:core_mini_axi_sim_interface"],
        "data": [
            ":matrix_c_api_dtcm_gemm_program",
            ":matrix_c_api_dtcm_gemm_high_program",
            ":matrix_c_api_dtcm_stct_program",
        ],
        "size": "large",
    },
)

template_rule(
    coralnpu_v2_binary,
    {
        name: {
            "itcm_size_kbytes": itcm,
            "stack_size_bytes": 512 if itcm == 64 else 128,
            "defines": ["GEMM_K=%d" % k],
            "deps": ["//sw/lib/gemm:coral_matrix_gemm_ddr"],
        }
        for name, itcm, k in [
            ("matrix_tma_dramsim3_gemm_program", 8, 128),
            ("matrix_tma_dramsim3_gemm_itcm64_program", 64, 128),
            ("matrix_tma_dramsim3_gemm_k256_program", 64, 256),
            ("matrix_tma_dramsim3_gemm_k512_program", 64, 512),
            ("matrix_tma_dramsim3_gemm_k1024_program", 64, 1024),
            ("matrix_tma_dramsim3_gemm_k1152_program", 64, 1152),
            ("matrix_tma_dramsim3_gemm_k1408_program", 64, 1408),
            ("matrix_tma_dramsim3_gemm_k1664_program", 64, 1664),
            ("matrix_tma_dramsim3_gemm_k1920_program", 64, 1920),
            ("matrix_tma_dramsim3_gemm_k2048_program", 64, 2048),
            ("matrix_tma_dramsim3_gemm_k2304_program", 64, 2304),
            ("matrix_tma_dramsim3_gemm_k2816_program", 64, 2816),
            ("matrix_tma_dramsim3_gemm_k3328_program", 64, 3328),
            ("matrix_tma_dramsim3_gemm_k3840_program", 64, 3840),
            ("matrix_tma_dramsim3_gemm_k4096_program", 64, 4096),
            ("matrix_tma_dramsim3_gemm_k4352_program", 64, 4352),
            ("matrix_tma_dramsim3_gemm_k4864_program", 64, 4864),
            ("matrix_tma_dramsim3_gemm_k5376_program", 64, 5376),
            ("matrix_tma_dramsim3_gemm_k5888_program", 64, 5888),
            ("matrix_tma_dramsim3_gemm_k6400_program", 64, 6400),
            ("matrix_tma_dramsim3_gemm_k6912_program", 64, 6912),
            ("matrix_tma_dramsim3_gemm_k7424_program", 64, 7424),
            ("matrix_tma_dramsim3_gemm_k7936_program", 64, 7936),
            ("matrix_tma_dramsim3_gemm_k8192_program", 64, 8192),
        ]
    },
    srcs = ["matrix_tma_dramsim3_gemm_program.cc"],
    dtcm_size_kbytes = 1088,
    scalar_dtcm_size_kbytes = 64,
)

MATRIX_ITCM64_TOP = "MatrixCoreMini_ITCM64KB_DTCM1088KBAxi"

template_rule(
    verilator_cocotb_model,
    {
        "matrix_tma_dramsim3_gemm_model": {
            "hdl_toplevel": "MatrixCoreMiniAxi",
            "verilog_source": "//hdl/chisel/src/coralnpu:MatrixCoreMiniAxi.sv",
        },
        "matrix_tma_dramsim3_gemm_itcm64_model": {
            "hdl_toplevel": MATRIX_ITCM64_TOP,
            "verilog_source": "//hdl/chisel/src/coralnpu:" + MATRIX_ITCM64_TOP + ".sv",
        },
    },
    trace = False,
    make_args = ["OPT_FAST=-O0"],
    make_jobs = 1,
    cflags = [flag for flag in VERILATOR_BUILD_ARGS if flag != "-DZVE32F_ON"] + ["-Wno-fatal"],
    vlt_tpl = "//tests/cocotb/performance:matrix_dtcm_gemm.vlt.tpl",
)

cocotb_test_suite(
    name = "matrix_tma_dramsim3_gemm",
    simulators = ["verilator"],
    testcases = ["c_api_tma_dramsim3_gemm"],
    verilator_model = ":matrix_tma_dramsim3_gemm_model",
    tests_kwargs = {
        "hdl_toplevel": "MatrixCoreMiniAxi",
        "waves": False,
        "seed": "42",
        "test_module": ["matrix_tma_dramsim3_gemm_test.py"],
        "deps": ["//coralnpu_test_utils:core_mini_axi_sim_interface"],
        "data": [":matrix_tma_dramsim3_gemm_program"],
        "size": "large",
    },
)

coralnpu_v2_binary(
    name = "matrix_c_api_dtcm_gemm_program",
    srcs = ["matrix_c_api_dtcm_gemm_program.cc"],
    dtcm_size_kbytes = 1088,
    scalar_dtcm_size_kbytes = 64,
    hdrs = [
        "//include:coral_tma.h",
        "//include:coral_matrix.h",
        "//include:coral_matrix_gemm.h",
        "//include:coral_matrix_tiling.h",
    ],
)

coralnpu_v2_binary(
    name = "matrix_c_api_dtcm_gemm_high_program",
    srcs = ["matrix_c_api_dtcm_gemm_program.cc"],
    defines = ["GEMM_HIGH_ADDRESS=1"],
    dtcm_size_kbytes = 1088,
    scalar_dtcm_size_kbytes = 64,
    hdrs = [
        "//include:coral_matrix.h",
        "//include:coral_matrix_gemm.h",
        "//include:coral_matrix_tiling.h",
    ],
)

coralnpu_v2_binary(
    name = "matrix_c_api_dtcm_stct_program",
    srcs = ["matrix_c_api_dtcm_stct_program.cc"],
    dtcm_size_kbytes = 1088,
    scalar_dtcm_size_kbytes = 64,
    hdrs = ["//include:coral_matrix.h"],
)

cocotb_test_suite(
    name = "matrix_tma_dramsim3_gemm_itcm64",
    simulators = ["verilator"],
    testcases = [
        "c_api_tma_dramsim3_gemm",
        "c_api_tma_dramsim3_gemm_k256",
        "c_api_tma_dramsim3_gemm_k512",
        "c_api_tma_dramsim3_gemm_k1024",
        "c_api_tma_dramsim3_gemm_k1152",
        "c_api_tma_dramsim3_gemm_k1408",
        "c_api_tma_dramsim3_gemm_k1664",
        "c_api_tma_dramsim3_gemm_k1920",
        "c_api_tma_dramsim3_gemm_k2048",
        "c_api_tma_dramsim3_gemm_k2304",
        "c_api_tma_dramsim3_gemm_k2816",
        "c_api_tma_dramsim3_gemm_k3328",
        "c_api_tma_dramsim3_gemm_k3840",
        "c_api_tma_dramsim3_gemm_k4096",
        "c_api_tma_dramsim3_gemm_k4352",
        "c_api_tma_dramsim3_gemm_k4864",
        "c_api_tma_dramsim3_gemm_k5376",
        "c_api_tma_dramsim3_gemm_k5888",
        "c_api_tma_dramsim3_gemm_k6400",
        "c_api_tma_dramsim3_gemm_k6912",
        "c_api_tma_dramsim3_gemm_k7424",
        "c_api_tma_dramsim3_gemm_k7936",
        "c_api_tma_dramsim3_gemm_k8192",
        "itcm64_high_address_fetch",
    ],
    verilator_model = ":matrix_tma_dramsim3_gemm_itcm64_model",
    tests_kwargs = {
        "hdl_toplevel": MATRIX_ITCM64_TOP,
        "waves": False,
        "seed": "42",
        "test_module": ["matrix_tma_dramsim3_gemm_test.py"],
        "deps": ["//coralnpu_test_utils:core_mini_axi_sim_interface"],
        "data": [
            ":matrix_tma_dramsim3_gemm_itcm64_program",
            ":matrix_tma_dramsim3_gemm_k256_program",
            ":matrix_tma_dramsim3_gemm_k512_program",
            ":matrix_tma_dramsim3_gemm_k1024_program",
            ":matrix_tma_dramsim3_gemm_k1152_program",
            ":matrix_tma_dramsim3_gemm_k1408_program",
            ":matrix_tma_dramsim3_gemm_k1664_program",
            ":matrix_tma_dramsim3_gemm_k1920_program",
            ":matrix_tma_dramsim3_gemm_k2048_program",
            ":matrix_tma_dramsim3_gemm_k2304_program",
            ":matrix_tma_dramsim3_gemm_k2816_program",
            ":matrix_tma_dramsim3_gemm_k3328_program",
            ":matrix_tma_dramsim3_gemm_k3840_program",
            ":matrix_tma_dramsim3_gemm_k4096_program",
            ":matrix_tma_dramsim3_gemm_k4352_program",
            ":matrix_tma_dramsim3_gemm_k4864_program",
            ":matrix_tma_dramsim3_gemm_k5376_program",
            ":matrix_tma_dramsim3_gemm_k5888_program",
            ":matrix_tma_dramsim3_gemm_k6400_program",
            ":matrix_tma_dramsim3_gemm_k6912_program",
            ":matrix_tma_dramsim3_gemm_k7424_program",
            ":matrix_tma_dramsim3_gemm_k7936_program",
            ":matrix_tma_dramsim3_gemm_k8192_program",
        ],
        "size": "large",
    },
)

cocotb_test_suite(
    name = "tma_system",
    simulators = ["verilator"],
    testcases = [
        "cpu_load_and_dependencies",
        "cpu_load_ignores_rresp",
        "cpu_store_and_dependencies",
        "cpu_store_ignores_bresp",
        "cpu_load_store_round_trip",
    ],
    verilator_model = "//tests/cocotb/performance:matrix_dtcm_gemm_model",
    tests_kwargs = {
        "hdl_toplevel": "MatrixCoreMiniAxi",
        "waves": False,
        "seed": "42",
        "test_module": ["tma_system_test.py"],
        "deps": ["//coralnpu_test_utils:core_mini_axi_sim_interface"],
        "size": "large",
    },
)

cocotb_test_suite(
    name = "dtcm_320kb_integration",
    simulators = ["verilator"],
    testcases = ["axi_debug_320kb", "lsu_dedicated_64kb"],
    verilator_model = "//tests/cocotb/performance:matrix_dtcm_gemm_model",
    tests_kwargs = {
        "hdl_toplevel": "MatrixCoreMiniAxi",
        "waves": False,
        "seed": "42",
        "test_module": ["dtcm_320kb_integration_test.py"],
        "deps": ["//coralnpu_test_utils:core_mini_axi_sim_interface"],
        "data": [":dtcm_320kb_lsu_program"],
        "size": "large",
    },
)

coralnpu_v2_binary(
    name = "dtcm_320kb_lsu_program",
    srcs = ["dtcm_320kb_lsu_program.cc"],
)

coralnpu_v2_binary(
    name = "matrix_c_api_multicreg_gemm_program",
    srcs = ["matrix_c_api_multicreg_gemm_program.cc"],
    hdrs = [
        "//include:coral_matrix.h",
        "//include:coral_matrix_gemm.h",
        "//include:coral_matrix_tiling.h",
    ],
)

coralnpu_v2_binary(
    name = "matrix_c_api_multicreg_gemm_packed_b_program",
    srcs = ["matrix_c_api_multicreg_gemm_packed_b_program.cc"],
    hdrs = ["//include:coral_matrix.h"],
)

coralnpu_v2_binary(
    name = "matrix_c_api_multicreg_smoke_program",
    srcs = ["matrix_c_api_multicreg_smoke_program.cc"],
    hdrs = [
        "//include:coral_matrix.h",
        "//include:coral_matrix_gemm.h",
        "//include:coral_matrix_tiling.h",
    ],
)

coralnpu_v2_binary(
    name = "matrix_c_api_multicreg_tail_program",
    srcs = ["matrix_c_api_multicreg_tail_program.cc"],
    hdrs = [
        "//include:coral_matrix.h",
        "//include:coral_matrix_gemm.h",
        "//include:coral_matrix_tiling.h",
    ],
)

coralnpu_v2_binary(
    name = "matrix_c_api_multicreg_n65_program",
    srcs = ["matrix_c_api_multicreg_n65_program.cc"],
    hdrs = [
        "//include:coral_matrix.h",
        "//include:coral_matrix_gemm.h",
        "//include:coral_matrix_tiling.h",
    ],
)

coralnpu_v2_binary(
    name = "matrix_c_api_multicreg_n129_program",
    srcs = ["matrix_c_api_multicreg_n129_program.cc"],
    hdrs = [
        "//include:coral_matrix.h",
        "//include:coral_matrix_gemm.h",
        "//include:coral_matrix_tiling.h",
    ],
)

coralnpu_v2_binary(
    name = "matrix_c_api_multicreg_n255_program",
    srcs = ["matrix_c_api_multicreg_n255_program.cc"],
    hdrs = [
        "//include:coral_matrix.h",
        "//include:coral_matrix_gemm.h",
        "//include:coral_matrix_tiling.h",
    ],
)

coralnpu_v2_binary(
    name = "matrix_c_api_multicreg_n257_program",
    srcs = ["matrix_c_api_multicreg_n257_program.cc"],
    hdrs = [
        "//include:coral_matrix.h",
        "//include:coral_matrix_gemm.h",
        "//include:coral_matrix_tiling.h",
    ],
)

coralnpu_v2_binary(
    name = "matrix_c_api_multicreg_m65_n257_k128_program",
    srcs = ["matrix_c_api_multicreg_m65_n257_k128_program.cc"],
    hdrs = [
        "//include:coral_matrix.h",
        "//include:coral_matrix_gemm.h",
        "//include:coral_matrix_tiling.h",
    ],
)

GEMM_ANY_SHAPES = [
    (1, 1, 1),
    (3, 65, 31),
    (33, 129, 33),
    (65, 257, 65),
    (3, 193, 127),
    (3, 65, 129),
    (3, 512, 128),
    (65, 256, 128),
]

[
    coralnpu_v2_binary(
        name = "matrix_c_api_gemm_m%d_n%d_k%d_program" % (m, n, k),
        srcs = ["matrix_c_api_gemm_any_program.cc"],
        defines = ["GEMM_M=%d" % m, "GEMM_N=%d" % n, "GEMM_K=%d" % k],
        dtcm_size_kbytes = 1088,
        scalar_dtcm_size_kbytes = 64,
        hdrs = [
            "//include:coral_matrix.h",
            "//include:coral_matrix_gemm.h",
            "//include:coral_matrix_tiling.h",
        ],
    )
    for m, n, k in GEMM_ANY_SHAPES
]

cocotb_test_suite(
    name = "matrix_cpu_dma_gemm_any",
    simulators = ["verilator", "vcs"],
    testcases = [
        "c_api_elf_gemm_m%d_n%d_k%d" % (m, n, k)
        for m, n, k in GEMM_ANY_SHAPES
    ] + [
        "c_api_elf_gemm_m65_n257_k65_backpressure",
        "c_api_elf_gemm_m65_n256_k128_backpressure",
    ],
    verilator_model = "//tests/cocotb/functional:matrix_cpu_dma_model",
    tests_kwargs = {
        "hdl_toplevel": "MatrixCoreMiniAxi",
        "waves": False,
        "seed": "42",
        "test_module": ["matrix_cpu_dma_test.py"],
        "deps": ["//coralnpu_test_utils:core_mini_axi_sim_interface"],
        "data": [
            ":matrix_c_api_gemm_m%d_n%d_k%d_program" % (m, n, k)
            for m, n, k in GEMM_ANY_SHAPES
        ],
        "size": "large",
    },
    vcs_build_args = VCS_BUILD_ARGS,
    vcs_data = [
        ":matrix_c_api_gemm_m%d_n%d_k%d_program" % (m, n, k)
        for m, n, k in GEMM_ANY_SHAPES
    ] + [":coverage_exclude.cfg", ":xprop.cfg"],
    vcs_defines = VCS_DEFINES,
    vcs_test_args = VCS_TEST_ARGS,
    vcs_verilog_sources = [
        "//hdl/chisel/src/coralnpu:matrix_core_axi_cc_library_verilog",
    ],
)

coralnpu_v2_binary(
    name = "matrix_c_api_gemm_m256_n512_k128_program",
    srcs = ["matrix_c_api_gemm_any_program.cc"],
    defines = ["GEMM_M=256", "GEMM_N=512", "GEMM_K=128"],
    hdrs = [
        "//include:coral_matrix.h",
        "//include:coral_matrix_gemm.h",
        "//include:coral_matrix_tiling.h",
    ],
)

cocotb_test_suite(
    name = "matrix_cpu_dma_gemm_rect",
    simulators = ["verilator", "vcs"],
    testcases = ["c_api_elf_gemm_m256_n512_k128"],
    verilator_model = ":matrix_cpu_dma_model",
    tests_kwargs = {
        "hdl_toplevel": "MatrixCoreMiniAxi",
        "waves": False,
        "seed": "42",
        "test_module": ["matrix_cpu_dma_test.py"],
        "deps": ["//coralnpu_test_utils:core_mini_axi_sim_interface"],
        "data": [":matrix_c_api_gemm_m256_n512_k128_program"],
        "size": "large",
    },
    vcs_build_args = VCS_BUILD_ARGS,
    vcs_data = [":matrix_c_api_gemm_m256_n512_k128_program", ":coverage_exclude.cfg", ":xprop.cfg"],
    vcs_defines = VCS_DEFINES,
    vcs_test_args = VCS_TEST_ARGS,
    vcs_verilog_sources = [
        "//hdl/chisel/src/coralnpu:matrix_core_axi_cc_library_verilog",
    ],
)

RVV_ASSEMBLY_TESTCASES = [
    "core_mini_rvv_load",
    "core_mini_rvv_add",
    "core_mini_vstart_store",
    "core_mini_vcsr_test",
    "core_mini_viota_test",
    "core_mini_vfirst_test",
    "core_mini_vcpop_exception_test",
    "core_mini_vcpop_test",
    "core_mini_vcompress_test",
    "core_mini_vmsbf_test",
    "core_mini_vmsof_test",
    "core_mini_vmsif_test",
    "core_mini_vill_test",
    "core_mini_vl_test",
    "vsetvl_test",
    "vslideup_test",
    "vslidedown_test",
    "vslide1up_test",
    "vslide1down_test",
]
# END_TESTCASES_FOR_rvv_assembly_cocotb_test

# BEGIN_TESTCASES_FOR_rvv_load_store_test
RVV_LOAD_STORE_TESTCASES = [
    "load_store_bits",
    "load_store_whole_register_test",
    "load_unit_masked",
    "load_unit_all_vtypes_test",
    ("load_strided_all_vtypes_test", "large"),
    "load8_index8",
    "load8_index8_seg",
    "load8_index16",
    ("load8_index16_seg", "large"),
    "load8_index32",
    ("load8_index32_seg", "large"),
    "load8_seg_unit",
    "load8_stride2_m1",
    "load8_stride2_m1_partial",
    "load8_stride2_mf4",
    "load16_index8",
    "load16_index8_seg",
    "load16_index16_seg",
    "load16_index32_seg",
    "load16_seg_unit",
    "load16_stride4_m1",
    "load16_stride4_m1_partial",
    "load16_stride4_mf2",
    "load32_index8",
    "load32_index8_seg",
    "load32_index16_seg",
    "load32_index32_seg",
    "load32_seg_unit",
    "load32_stride8_m1",
    "load32_stride8_m1_partial",
    "load_store8_unit_m2",
    "load_store16_unit_m2",
    "load_store32_unit_m2",
    "load8_segment2_stride6_m1",
    "load16_segment2_stride6_m1",
    "store_unit_masked",
    "store_unit_all_vtypes_test",
    ("store_strided_all_vtypes_test", "large"),
    "store8_index8",
    "store8_index8_seg",
    "store8_index16",
    "store8_index32",
    "store16_index8",
    "store16_index16",
    "store16_index32",
    "store32_index8",
    "store32_index16",
    "store32_index32",
    "store8_seg_unit",
    "store16_seg_unit",
    "store32_seg_unit",
    "load_store8_test",
]
# END_TESTCASES_FOR_rvv_load_store_test

# BEGIN_TESTCASES_FOR_rvv_arithmetic_cocotb_test
RVV_ARITHMETIC_TESTCASES = [
    "arithmetic_m1_vanilla_ops",
    "reduction_m1_vanilla_ops",
    "reduction_m1_failure_ops",
    "widen_math_ops_test_impl",
    "vnclip_test",
    "vnclipu_test",
    "vnsra_test",
    "vnsrl_test",
    ("binary_op_vx", "large"),
]
# END_TESTCASES_FOR_rvv_arithmetic_cocotb_test

COCOTB_DEBUG_TEST_BINARY_TARGETS = [
    ":fptr.elf",
    ":loop.elf",
    ":math.elf",
    ":noop.elf",
    ":registers.elf",
]

CORE_MINI_AXI_DEBUG_COMMON_TEST_KWARGS = {
    "deps": [
        "//coralnpu_test_utils:core_mini_axi_sim_interface",
        "//coralnpu_test_utils:core_mini_axi_pyocd_gdbserver",
        "@bazel_tools//tools/python/runfiles",
    ],
    "waves": False,
    "seed": "42",
    "test_module": ["core_mini_axi_debug.py"],
    "data": COCOTB_DEBUG_TEST_BINARY_TARGETS,
    "default_testcase_size": "medium",
    "size": "medium",
}

template_rule(
    cocotb_test_suite,
    {
        "core_mini_axi_debug_cocotb": {
            "tests_kwargs": dict(
                CORE_MINI_AXI_DEBUG_COMMON_TEST_KWARGS,
                hdl_toplevel = "CoreMiniAxi",
            ),
            "vcs_verilog_sources": ["//hdl/chisel/src/coralnpu:core_mini_axi_cc_library_verilog"],
            "verilator_model": ":core_mini_axi_model",
        },
        "rvv_core_mini_axi_debug_cocotb": {
            "tests_kwargs": dict(
                CORE_MINI_AXI_DEBUG_COMMON_TEST_KWARGS,
                hdl_toplevel = "RvvCoreMiniAxi",
            ),
            "vcs_verilog_sources": ["//hdl/chisel/src/coralnpu:rvv_core_mini_axi_cc_library_verilog"],
            "verilator_model": ":rvv_core_mini_axi_model",
        },
    },
    simulators = [
        "verilator",
        "vcs",
    ],
    testcases = CORE_MINI_AXI_DEBUG_TESTCASES,
    testcases_vname = "CORE_MINI_AXI_DEBUG_TESTCASES",
    vcs_build_args = VCS_BUILD_ARGS,
    vcs_data = COCOTB_DEBUG_TEST_BINARY_TARGETS + [
        ":coverage_exclude.cfg",
        ":xprop.cfg",
    ],
    vcs_defines = VCS_DEFINES,
    vcs_test_args = VCS_TEST_ARGS,
)

cocotb_test_suite(
    name = "rvv_assembly_cocotb_test",
    simulators = [
        "verilator",
        "vcs",
    ],
    testcases = RVV_ASSEMBLY_TESTCASES,
    testcases_vname = "RVV_ASSEMBLY_TESTCASES",
    tests_kwargs = {
        "hdl_toplevel": "RvvCoreMiniAxi",
       "waves": False,
        "seed": "42",
        "test_module": ["rvv_assembly_cocotb_test.py"],
        "deps": [
            "//coralnpu_test_utils:core_mini_axi_sim_interface",
            "//coralnpu_test_utils:rvv_type_util",
            "//coralnpu_test_utils:sim_test_fixture",
            requirement("tqdm"),
            "@bazel_tools//tools/python/runfiles",
        ],
        "data": ["//tests/cocotb/rvv:rvv_assem_tests"],
        "default_testcase_size": "medium",
        "size": "medium",
    },
    vcs_build_args = VCS_BUILD_ARGS,
    vcs_data = ["//tests/cocotb/rvv:rvv_assem_tests"] + [
        ":coverage_exclude.cfg",
        ":xprop.cfg"
    ],
    vcs_defines = VCS_DEFINES,
    vcs_test_args = VCS_TEST_ARGS,
    vcs_verilog_sources = ["//hdl/chisel/src/coralnpu:rvv_core_mini_axi_cc_library_verilog"],
    verilator_model = ":rvv_core_mini_axi_model",
)

coralnpu_v2_binary(
    name = "loop",
    srcs = [
        "loop.S",
    ],
)

coralnpu_v2_binary(
    name = "align_test",
    srcs = [
        "align_test.cc",
    ],
)

# Generate WFI targets for each slot (for elf generation)
template_rule(
    coralnpu_v2_binary,
    get_wfi_slot_targets(),
)


coralnpu_v2_binary(
    name = "finish_txn_before_halt",
    srcs = [
        "finish_txn_before_halt.cc",
    ],
)

coralnpu_v2_binary(
    name = "unreachable_prefetch_fault",
    srcs = [
        "unreachable_prefetch_fault.cc",
    ],
)

coralnpu_v2_binary(
    name = "stress_test",
    srcs = [
        "stress_test.cc",
    ],
)

coralnpu_v2_binary(
    name = "float_csr_interlock_test",
    srcs = [
        "float_csr_interlock_test.S",
    ],
)

coralnpu_v2_binary(
    name = "frm_test",
    srcs = [
        "frm_test.cc",
    ],
    copts = [
        "-std=c++20",
    ],
)

coralnpu_v2_binary(
    name = "fptr",
    srcs = [
        "fptr.cc",
    ],
)

coralnpu_v2_binary(
    name = "math",
    srcs = [
        "math.cc",
    ],
)

coralnpu_v2_binary(
    name = "noop",
    srcs = [
        "noop.cc",
    ],
)

coralnpu_v2_binary(
    name = "registers",
    srcs = [
        "registers.S",
    ],
)

coralnpu_v2_binary(
    name = "float_store",
    srcs = ["float_store.cc"],
)

coralnpu_v2_binary(
    name = "vector_store",
    srcs = ["vector_store.cc"],
)

coralnpu_v2_binary(
    name = "vector_store_fault",
    srcs = ["vector_store_fault.cc"],
)

cocotb_test_suite(
    name = "rvv_load_store_test",
    simulators = [
        "verilator",
        "vcs",
    ],
    testcases = RVV_LOAD_STORE_TESTCASES,
    testcases_vname = "RVV_LOAD_STORE_TESTCASES",
    tests_kwargs = {
        "hdl_toplevel": "RvvCoreMiniAxi",
       "waves": False,
        "seed": "42",
        "test_module": ["rvv_load_store_test.py"],
        "deps": [
            "//coralnpu_test_utils:rvv_type_util",
            "//coralnpu_test_utils:sim_test_fixture",
            "@bazel_tools//tools/python/runfiles",
            requirement("tqdm"),
        ],
        "data": ["//tests/cocotb/rvv/load_store:rvv_load_store_tests"],
        "default_testcase_size": "medium",
        "size": "enormous",
    },
    vcs_build_args = VCS_BUILD_ARGS,
    vcs_data = ["//tests/cocotb/rvv/load_store:rvv_load_store_tests"] + [
        ":coverage_exclude.cfg",
        ":xprop.cfg"
    ],
    vcs_defines = VCS_DEFINES,
    vcs_test_args = VCS_TEST_ARGS,
    vcs_verilog_sources = ["//hdl/chisel/src/coralnpu:rvv_core_mini_axi_cc_library_verilog"],
    verilator_model = ":rvv_core_mini_axi_model",
)

cocotb_test_suite(
    name = "rvv_arithmetic_cocotb_test",
    simulators = [
        "verilator",
        "vcs",
    ],
    testcases = RVV_ARITHMETIC_TESTCASES,
    testcases_vname = "RVV_ARITHMETIC_TESTCASES",
    tests_kwargs = {
        "hdl_toplevel": "RvvCoreMiniAxi",
       "waves": False,
        "seed": "42",
        "test_module": ["rvv_arithmetic_cocotb_test.py"],
        "deps": [
            "//coralnpu_test_utils:sim_test_fixture",
            "@bazel_tools//tools/python/runfiles",
            requirement("tqdm"),
        ],
        "data": ["//tests/cocotb/rvv/arithmetics:rvv_arith_tests"],
        "default_testcase_size": "medium",
        "size": "large",
    },
    vcs_build_args = VCS_BUILD_ARGS,
    vcs_data = ["//tests/cocotb/rvv/arithmetics:rvv_arith_tests"] + [
        ":coverage_exclude.cfg",
        ":xprop.cfg"
    ],
    vcs_defines = VCS_DEFINES,
    vcs_test_args = VCS_TEST_ARGS,
    vcs_verilog_sources = ["//hdl/chisel/src/coralnpu:rvv_core_mini_axi_cc_library_verilog"],
    verilator_model = ":rvv_core_mini_axi_model",
)

pkg_zip(
    name = "rvv_test_binaries",
    srcs = [
        "//tests/cocotb/rvv/arithmetics:rvv_arith_tests",
        "//tests/cocotb/rvv/load_store:rvv_load_store_tests",
    ],
)

# BEGIN_TESTCASES_FOR_rvv_ml_ops_cocotb_test
RVV_ML_OPS_TESTCASES = [
    "core_mini_rvv_matmul_test",
]
# END_TESTCASES_FOR_rvv_ml_ops_cocotb_test

cocotb_test_suite(
    name = "rvv_ml_ops_cocotb_test",
    simulators = [
        "verilator",
        "vcs",
    ],
    testcases = RVV_ML_OPS_TESTCASES,
    testcases_vname = "RVV_ML_OPS_TESTCASES",
    tests_kwargs = {
        "hdl_toplevel": "RvvCoreMiniAxi",
       "waves": False,
        "seed": "42",
        "test_module": ["rvv_ml_ops_cocotb_test.py"],
        "deps": [
            "//coralnpu_test_utils:sim_test_fixture",
            "@bazel_tools//tools/python/runfiles",
        ],
        "data": ["//tests/cocotb/rvv/ml_ops:rvv_mlop_tests"],
        "size": "medium",
    },
    vcs_build_args = VCS_BUILD_ARGS,
    vcs_data = ["//tests/cocotb/rvv/ml_ops:rvv_mlop_tests"] + [
        ":coverage_exclude.cfg",
        ":xprop.cfg"
    ],
    vcs_defines = VCS_DEFINES,
    vcs_test_args = VCS_TEST_ARGS,
    vcs_verilog_sources = ["//hdl/chisel/src/coralnpu:rvv_core_mini_axi_cc_library_verilog"],
    verilator_model = ":rvv_core_mini_axi_model",
)

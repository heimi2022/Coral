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

"""Rules for generating linker scripts."""

def _generate_linker_script_impl(ctx):
    """Implementation for the generate_linker_script rule."""
    output_script = ctx.outputs.out
    template = ctx.file.src

    # Default ITCM size is 8KB, DTCM is 256KB.
    # From //hdl/chisel/src/coralnpu:Parameters.scala
    itcm_size_kbytes_default = 8
    dtcm_size_kbytes_default = 256
    dtcm_origin_default = "0x00010000"
    dtcm_origin_highmem = "0x00100000"
    dtcm_origin = dtcm_origin_default
    dtcm_length = ctx.attr.dtcm_size_kbytes
    matrix_dtcm_memory = ""
    matrix_dtcm_section = ""
    scalar_dtcm_size_kbytes = ctx.attr.scalar_dtcm_size_kbytes
    if scalar_dtcm_size_kbytes:
        if scalar_dtcm_size_kbytes >= ctx.attr.dtcm_size_kbytes:
            fail("scalar_dtcm_size_kbytes must be smaller than dtcm_size_kbytes")
        # Match CoralMemoryMap's 64 KiB-aligned DTCM base in the split layout.
        dtcm_base = max(0x00010000, ctx.attr.itcm_size_kbytes * 1024)
        dtcm_base = (dtcm_base + 0xFFFF) & ~0xFFFF
        matrix_dtcm_size_kbytes = ctx.attr.dtcm_size_kbytes - scalar_dtcm_size_kbytes
        scalar_dtcm_base = dtcm_base + matrix_dtcm_size_kbytes * 1024
        matrix_dtcm_memory = "MATRIX_DTCM(rw): ORIGIN = %d, LENGTH = %dK" % (dtcm_base, matrix_dtcm_size_kbytes)
        matrix_dtcm_section = """.matrix_data : ALIGN(64) {
        __matrix_data_start__ = .;
        *(.matrix_data)
        *(.matrix_data.*)
        . = ALIGN(64);
        __matrix_data_end__ = .;
    } > MATRIX_DTCM"""
        dtcm_origin = str(scalar_dtcm_base)
        dtcm_length = scalar_dtcm_size_kbytes
    elif ctx.attr.itcm_size_kbytes != itcm_size_kbytes_default or ctx.attr.dtcm_size_kbytes != dtcm_size_kbytes_default:
        dtcm_origin = dtcm_origin_highmem

    stack_size_bytes_default = 128
    stack_size = ctx.attr.stack_size_bytes if ctx.attr.stack_size_bytes else stack_size_bytes_default

    substitutions = {
        "@@ITCM_LENGTH@@": str(ctx.attr.itcm_size_kbytes),
        "@@DTCM_LENGTH@@": str(dtcm_length),
        "@@DTCM_ORIGIN@@": dtcm_origin,
        "@@MATRIX_DTCM_MEMORY@@": matrix_dtcm_memory,
        "@@MATRIX_DTCM_SECTION@@": matrix_dtcm_section,
        "@@STACK_SIZE@@": str(stack_size),
    }

    ctx.actions.expand_template(
        template = template,
        output = output_script,
        substitutions = substitutions,
    )

generate_linker_script = rule(
    implementation = _generate_linker_script_impl,
    attrs = {
        "src": attr.label(mandatory = True, allow_single_file = True),
        "out": attr.output(mandatory = True),
        "itcm_size_kbytes": attr.int(mandatory = True),
        "dtcm_size_kbytes": attr.int(mandatory = True),
        "scalar_dtcm_size_kbytes": attr.int(default = 0),
        "stack_size_bytes": attr.int(default = 128),
    },
)

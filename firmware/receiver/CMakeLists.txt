# Copyright (c) 2026 The syndactyl authors
# SPDX-License-Identifier: Apache-2.0

cmake_minimum_required(VERSION 3.20.0)
find_package(Zephyr REQUIRED HINTS $ENV{ZEPHYR_BASE})
project(syndactyl_receiver)

set(COMMON ${CMAKE_CURRENT_SOURCE_DIR}/../common/src)
target_sources(app PRIVATE src/main.c src/audio_out.c src/link.c src/hid_out.c src/remote.c src/mic_in.c src/data_out.c
	${COMMON}/usb_device.c ${COMMON}/uf2_bootloader.c ${COMMON}/watch_link.c ${COMMON}/clip_key.c ${COMMON}/adpcm.c
	${COMMON}/siri_remote.c ${COMMON}/keymap.c ${COMMON}/touchpad.c)
target_include_directories(app PRIVATE ${COMMON})
target_compile_definitions(app PRIVATE SYNDACTYL_USB_PRODUCT="syndactyl receiver")

# The Siri Remote's audio is Opus (CELT-only, 16 kHz mono, 20 ms frames), decoded on the board with libopus
# (BSD-3-Clause, https://opus-codec.org). Its source is not in this repository: clone it once into the Zephyr workspace,
#   git clone --depth 1 --branch v1.6.1 https://github.com/xiph/opus <workspace>/modules/lib/opus
# or pass -DOPUS_DIR=<path>. Built fixed-point, decoder only (the linker drops the encoder).
set(OPUS_DIR "$ENV{ZEPHYR_BASE}/../modules/lib/opus" CACHE PATH "libopus source")
if(NOT EXISTS "${OPUS_DIR}/include/opus.h")
	message(FATAL_ERROR "libopus not found at ${OPUS_DIR}: see the comment above this line")
endif()
# The source lists come from libopus's own Makefile fragments (one "NAME = file file ..." with continued lines each).
function(opus_sources mkfile var out)
	file(READ "${OPUS_DIR}/${mkfile}" content)
	string(REPLACE "\\\n" " " content "${content}")
	if(NOT content MATCHES "(^|\n)${var} = ([^\n]*)")
		message(FATAL_ERROR "no ${var} in ${OPUS_DIR}/${mkfile}")
	endif()
	separate_arguments(files UNIX_COMMAND "${CMAKE_MATCH_2}")
	list(TRANSFORM files PREPEND "${OPUS_DIR}/")
	set(${out} ${files} PARENT_SCOPE)
endfunction()
opus_sources(celt_sources.mk CELT_SOURCES celt)
opus_sources(silk_sources.mk SILK_SOURCES silk)
opus_sources(silk_sources.mk SILK_SOURCES_FIXED silk_fixed)
add_library(opus STATIC ${celt} ${silk} ${silk_fixed}
	${OPUS_DIR}/src/opus.c ${OPUS_DIR}/src/opus_decoder.c ${OPUS_DIR}/src/extensions.c)
target_include_directories(opus PRIVATE ${OPUS_DIR}/celt ${OPUS_DIR}/silk ${OPUS_DIR}/silk/fixed ${OPUS_DIR}/src
	${OPUS_DIR} PUBLIC ${OPUS_DIR}/include)
target_compile_definitions(opus PRIVATE OPUS_BUILD FIXED_POINT DISABLE_FLOAT_API VAR_ARRAYS)
target_compile_options(opus PRIVATE -w)
target_link_libraries(opus PRIVATE zephyr_interface) # the target's CPU, ABI and libc flags
target_link_libraries(app PRIVATE opus)

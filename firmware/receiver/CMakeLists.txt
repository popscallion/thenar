# Copyright (c) 2026 The syndactyl authors
# SPDX-License-Identifier: Apache-2.0

cmake_minimum_required(VERSION 3.20.0)
find_package(Zephyr REQUIRED HINTS $ENV{ZEPHYR_BASE})
project(syndactyl_receiver)

set(COMMON ${CMAKE_CURRENT_SOURCE_DIR}/../common/src)
target_sources(app PRIVATE src/main.c src/audio_out.c src/link.c
	${COMMON}/usb_device.c ${COMMON}/uf2_bootloader.c ${COMMON}/keyboard.c ${COMMON}/watch_link.c ${COMMON}/clip_key.c ${COMMON}/adpcm.c)
target_include_directories(app PRIVATE ${COMMON})
target_compile_definitions(app PRIVATE SYNDACTYL_USB_PRODUCT="syndactyl receiver")

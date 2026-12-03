# Copyright (c) 2026 The syndactyl authors
# SPDX-License-Identifier: Apache-2.0

cmake_minimum_required(VERSION 3.20.0)
find_package(Zephyr REQUIRED HINTS $ENV{ZEPHYR_BASE})
project(syndactyl_receiver_c6)

set(COMMON ${CMAKE_CURRENT_SOURCE_DIR}/../common/src)
target_sources(app PRIVATE src/main.c src/hog.c src/serial_out.c src/events.c
	${COMMON}/watch_link.c ${COMMON}/clip_key.c ${COMMON}/siri_remote.c ${COMMON}/keymap.c ${COMMON}/touchpad.c ${COMMON}/adpcm.c)
target_include_directories(app PRIVATE ${COMMON})

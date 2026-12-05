/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * A second USB serial port for data, beside the console: text lines in the protocol the ESP32-C6 stand-in uses on its
 * one port ("SYN START <clip> <rate> opus", "SYN OPUS <clip> <seq> <base64>", "SYN STOP <clip>"), plus
 * "SYN PCM <clip> <seq> <base64>" for 16-bit samples from the board's own microphone. Used by the microphone
 * benchmark; the helper on the computer (receiver-c6/host) records what arrives. Lines are dropped while no program on
 * the computer has the port open, and when the queue is full (counted).
 */

#ifndef SYNDACTYL_DATA_OUT_H_
#define SYNDACTYL_DATA_OUT_H_

#include <stddef.h>
#include <stdint.h>

int data_out_init(void);

/* Queue one line (the newline is added). Returns 0, or -EAGAIN (port not open) or -ENOMEM (queue full). */
int data_out_line(const char *fmt, ...) __printf_like(1, 2);

/* Queue "SYN <kind> <clip> <seq> <base64 of bytes>". */
int data_out_bytes(const char *kind, uint32_t clip, uint16_t seq, const uint8_t *bytes, size_t len);

struct data_out_stats {
	uint32_t lines;
	uint32_t dropped; /* lines that did not fit in the queue */
	uint32_t closed;  /* lines dropped because no program had the port open */
};

void data_out_get_stats(struct data_out_stats *stats);

#endif

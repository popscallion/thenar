/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * Lines out of the USB serial port, every one starting "SYN ", written by one thread so lines never interleave. The
 * helper on the computer reads these; anything else on the port (boot messages, warnings) it ignores.
 */

#ifndef SYNDACTYL_SERIAL_OUT_H_
#define SYNDACTYL_SERIAL_OUT_H_

#include <stddef.h>
#include <stdint.h>

/* Queue one line, "SYN " plus the formatted text. Dropped, and counted, if the queue is full. */
void serial_out_line(const char *fmt, ...) __printf_like(1, 2);

/* Queue "SYN AUD <clip> <base64 of data>". */
void serial_out_audio(uint32_t clip_id, const uint8_t *data, size_t len);

/* Queue "SYN OPUS <clip> <seq> <base64 of one Opus frame>", the Siri Remote's audio. */
void serial_out_opus(uint32_t clip_id, uint16_t seq, const uint8_t *data, size_t len);

/* Bytes queued and not yet written to the port. */
size_t serial_out_pending(void);

/* Throw away whatever is queued. */
void serial_out_flush(void);

/* Lines dropped because the queue was full. */
uint32_t serial_out_dropped(void);

#endif

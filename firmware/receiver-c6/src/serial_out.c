/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 */

#include <stdarg.h>
#include <stdio.h>

#include <zephyr/device.h>
#include <zephyr/drivers/uart.h>
#include <zephyr/kernel.h>
#include <zephyr/spinlock.h>
#include <zephyr/sys/base64.h>
#include <zephyr/sys/ring_buffer.h>

#include "serial_out.h"

/* About 1.5 s of audio lines at the watch's rate (8 kB/s of ADPCM, a third more as base64); the Siri Remote's Opus is
 * slower (about 4.5 kB/s).
 */
#define QUEUE_BYTES  16384
#define LINE_MAX     400
#define WRITER_STACK 1024
#define WRITER_PRIO  6

static const struct device *const port = DEVICE_DT_GET(DT_CHOSEN(zephyr_console));
RING_BUF_DECLARE(queue, QUEUE_BYTES);
static struct k_spinlock lock;
static K_SEM_DEFINE(queued, 0, 1);
static uint32_t dropped;

static void enqueue(const char *line, size_t len)
{
	k_spinlock_key_t key = k_spin_lock(&lock);

	if (ring_buf_space_get(&queue) < len) {
		dropped++;
	} else {
		ring_buf_put(&queue, (const uint8_t *)line, len);
	}
	k_spin_unlock(&lock, key);
	k_sem_give(&queued);
}

void serial_out_line(const char *fmt, ...)
{
	char line[LINE_MAX];
	va_list args;
	int n = snprintf(line, sizeof(line), "SYN ");

	va_start(args, fmt);
	n += vsnprintf(line + n, sizeof(line) - n - 1, fmt, args);
	va_end(args);
	if (n > (int)sizeof(line) - 2) {
		n = sizeof(line) - 2;
	}
	line[n++] = '\n';
	enqueue(line, n);
}

void serial_out_audio(uint32_t clip_id, const uint8_t *data, size_t len)
{
	char line[LINE_MAX];
	size_t used;
	int n = snprintf(line, sizeof(line), "SYN AUD %u ", clip_id);

	if (base64_encode((uint8_t *)line + n, sizeof(line) - n - 1, &used, data, len) != 0) {
		dropped++;
		return;
	}
	n += used;
	line[n++] = '\n';
	enqueue(line, n);
}

void serial_out_opus(uint32_t clip_id, uint16_t seq, const uint8_t *data, size_t len)
{
	char line[LINE_MAX];
	size_t used;
	int n = snprintf(line, sizeof(line), "SYN OPUS %u %u ", clip_id, seq);

	if (base64_encode((uint8_t *)line + n, sizeof(line) - n - 1, &used, data, len) != 0) {
		dropped++;
		return;
	}
	n += used;
	line[n++] = '\n';
	enqueue(line, n);
}

size_t serial_out_pending(void)
{
	k_spinlock_key_t key = k_spin_lock(&lock);
	size_t n = ring_buf_size_get(&queue);

	k_spin_unlock(&lock, key);
	return n;
}

void serial_out_flush(void)
{
	k_spinlock_key_t key = k_spin_lock(&lock);

	ring_buf_reset(&queue);
	k_spin_unlock(&lock, key);
}

uint32_t serial_out_dropped(void)
{
	return dropped;
}

/* The one writer: drains the queue to the port. With no computer reading, the port driver drops bytes after a short
 * timeout instead of blocking, so the queue still drains.
 */
static void writer(void *a, void *b, void *c)
{
	uint8_t chunk[64];

	ARG_UNUSED(a);
	ARG_UNUSED(b);
	ARG_UNUSED(c);
	while (true) {
		k_spinlock_key_t key = k_spin_lock(&lock);
		uint32_t n = ring_buf_get(&queue, chunk, sizeof(chunk));

		k_spin_unlock(&lock, key);
		if (n == 0) {
			k_sem_take(&queued, K_FOREVER);
			continue;
		}
		for (uint32_t i = 0; i < n; i++) {
			uart_poll_out(port, chunk[i]);
		}
	}
}

K_THREAD_DEFINE(serial_out_tid, WRITER_STACK, writer, NULL, NULL, NULL, WRITER_PRIO, 0, 0);

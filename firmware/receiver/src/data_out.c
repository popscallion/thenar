/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * See data_out.h. Lines go into a byte queue, which the USB serial driver drains in whole chunks from its
 * interrupt-driven transmit path (a byte at a time is too slow for about 50 KB/s of audio).
 */

#include <errno.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

#include <zephyr/device.h>
#include <zephyr/drivers/uart.h>
#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/sys/base64.h>

#include "data_out.h"

LOG_MODULE_REGISTER(data_out, LOG_LEVEL_INF);

#define QUEUE_BYTES (16 * 1024)
#define LINE_MAX    1024 /* "SYN PCM" with 640 bytes of samples is about 880 characters */

static const struct device *const port = DEVICE_DT_GET(DT_NODELABEL(cdc_acm_data));

/* A byte queue: head is the next byte to send, used the bytes waiting. */
static uint8_t queue[QUEUE_BYTES];
static size_t head, used;
static struct k_spinlock lock;
static struct data_out_stats stats;

static void on_uart(const struct device *dev, void *user_data)
{
	ARG_UNUSED(user_data);
	uart_irq_update(dev);
	while (uart_irq_tx_ready(dev) > 0) {
		k_spinlock_key_t key = k_spin_lock(&lock);
		size_t n = MIN(used, QUEUE_BYTES - head); /* the contiguous run from head */

		if (n == 0) {
			uart_irq_tx_disable(dev);
			k_spin_unlock(&lock, key);
			break;
		}
		int sent = uart_fifo_fill(dev, &queue[head], MIN(n, 256));

		if (sent > 0) {
			head = (head + sent) % QUEUE_BYTES;
			used -= sent;
		}
		k_spin_unlock(&lock, key);
		if (sent <= 0) {
			break;
		}
	}
}

int data_out_init(void)
{
	if (!device_is_ready(port)) {
		LOG_ERR("the data port is not ready");
		return -ENODEV;
	}
	uart_irq_callback_set(port, on_uart);
	return 0;
}

static int queue_put(const char *text, size_t len)
{
	uint32_t dtr = 0;
	int err = 0;

	if (uart_line_ctrl_get(port, UART_LINE_CTRL_DTR, &dtr) != 0 || !dtr) {
		stats.closed++;
		return -EAGAIN;
	}
	k_spinlock_key_t key = k_spin_lock(&lock);

	if (QUEUE_BYTES - used < len) {
		stats.dropped++;
		err = -ENOMEM;
	} else {
		size_t tail = (head + used) % QUEUE_BYTES;
		size_t first = MIN(len, QUEUE_BYTES - tail);

		memcpy(&queue[tail], text, first);
		memcpy(queue, text + first, len - first);
		used += len;
		stats.lines++;
	}
	k_spin_unlock(&lock, key);
	if (!err) {
		uart_irq_tx_enable(port);
	}
	return err;
}

int data_out_line(const char *fmt, ...)
{
	char line[160];
	va_list ap;
	int n;

	va_start(ap, fmt);
	n = vsnprintf(line, sizeof(line) - 1, fmt, ap);
	va_end(ap);
	if (n < 0) {
		return -EINVAL;
	}
	n = MIN(n, (int)sizeof(line) - 2);
	line[n++] = '\n';
	return queue_put(line, n);
}

int data_out_bytes(const char *kind, uint32_t clip, uint16_t seq, const uint8_t *bytes, size_t len)
{
	static char line[LINE_MAX];
	static K_MUTEX_DEFINE(line_lock); /* the remote's frames and the board's microphone come from two threads */
	size_t olen = 0;
	int n;
	int err;

	k_mutex_lock(&line_lock, K_FOREVER);
	n = snprintf(line, sizeof(line), "SYN %s %u %u ", kind, clip, seq);
	if (n < 0 || base64_encode((uint8_t *)line + n, sizeof(line) - n - 1, &olen, bytes, len) != 0) {
		k_mutex_unlock(&line_lock);
		return -EINVAL;
	}
	n += olen;
	line[n++] = '\n';
	err = queue_put(line, n);
	k_mutex_unlock(&line_lock);
	return err;
}

void data_out_get_stats(struct data_out_stats *out)
{
	*out = stats;
}

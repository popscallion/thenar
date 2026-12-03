/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 */

#include <stdarg.h>
#include <stdio.h>

#include <zephyr/kernel.h>

#include "events.h"
#include "serial_out.h"

#define EVENTS     96
#define EVENT_TEXT 64

static struct {
	int64_t at;
	char text[EVENT_TEXT];
} log[EVENTS];
static uint32_t next;  /* where the next event goes */
static uint32_t total; /* events added since the last clear */
static K_MUTEX_DEFINE(lock);

void event_add(const char *fmt, ...)
{
	va_list args;

	k_mutex_lock(&lock, K_FOREVER);
	log[next].at = k_uptime_get();
	va_start(args, fmt);
	vsnprintf(log[next].text, EVENT_TEXT, fmt, args);
	va_end(args);
	next = (next + 1) % EVENTS;
	total++;
	k_mutex_unlock(&lock);
}

void events_print(void)
{
	k_mutex_lock(&lock, K_FOREVER);
	uint32_t kept = total < EVENTS ? total : EVENTS;
	uint32_t first = (next + EVENTS - kept) % EVENTS;

	serial_out_line("SAY events: %u kept of %u", kept, total);
	for (uint32_t i = 0; i < kept; i++) {
		uint32_t at = (first + i) % EVENTS;

		serial_out_line("SAY ev %lld.%03lld %s", log[at].at / 1000, log[at].at % 1000, log[at].text);
	}
	k_mutex_unlock(&lock);
	int64_t now = k_uptime_get();

	serial_out_line("SAY events end; uptime now %lld.%03lld", now / 1000, now % 1000);
}

void events_clear(void)
{
	k_mutex_lock(&lock, K_FOREVER);
	next = 0;
	total = 0;
	k_mutex_unlock(&lock);
}

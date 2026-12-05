/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 */

#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>

#include "clip_key.h"

LOG_MODULE_REGISTER(clip_key, LOG_LEVEL_INF);

/* After a clip ends, wait at most this long for its audio to go out before releasing the key anyway. */
#define DRAIN_LIMIT_MS 3000
#define DRAIN_POLL_MS  5

static const struct clip_key_ops *ops;
static uint32_t tail_ms = 200;
static uint32_t release_tail_ms = 200; /* this release's tail: tail_ms, or longer (clip_key_release_after) */
static int64_t drain_started;
static bool releasing;
static bool continued;
static bool tail_running;
/* Touched by the Bluetooth receive thread, by the handhelds' own work items and by the system work queue. */
static K_MUTEX_DEFINE(key_lock);

static void release_step(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(release_work, release_step);

static void release_step(struct k_work *work)
{
	struct k_work_delayable *dwork = k_work_delayable_from_work(work);
	bool drained;
	bool timed_out;

	k_mutex_lock(&key_lock, K_FOREVER);
	if (!releasing) {
		k_mutex_unlock(&key_lock);
		return; /* a new clip pressed the key meanwhile */
	}
	if (!tail_running) {
		drained = ops->pending() == 0;
		timed_out = k_uptime_get() - drain_started > DRAIN_LIMIT_MS;
		if (!drained && !timed_out) {
			k_work_reschedule(dwork, K_MSEC(DRAIN_POLL_MS));
			k_mutex_unlock(&key_lock);
			return;
		}
		if (!drained) {
			LOG_WRN("audio not collected within %d ms: dropped", DRAIN_LIMIT_MS);
			ops->flush();
		}
		tail_running = true;
		k_work_reschedule(dwork, K_MSEC(release_tail_ms));
		k_mutex_unlock(&key_lock);
		return;
	}
	releasing = false;
	tail_running = false;
	ops->key(false);
	k_mutex_unlock(&key_lock);
}

void clip_key_init(const struct clip_key_ops *o)
{
	ops = o;
}

int clip_key_press(void)
{
	int err;

	k_mutex_lock(&key_lock, K_FOREVER);
	continued = releasing; /* pressed again before the last clip's key came up: one dictation */
	releasing = false;
	tail_running = false;
	k_work_cancel_delayable(&release_work);
	err = ops->key(true);
	k_mutex_unlock(&key_lock);
	return err;
}

void clip_key_release(void)
{
	clip_key_release_after(0);
}

void clip_key_release_after(uint32_t hold_ms)
{
	k_mutex_lock(&key_lock, K_FOREVER);
	release_tail_ms = MAX(tail_ms, hold_ms);
	releasing = true;
	tail_running = false;
	drain_started = k_uptime_get();
	k_work_reschedule(&release_work, K_MSEC(DRAIN_POLL_MS));
	k_mutex_unlock(&key_lock);
}

bool clip_key_continued(void)
{
	return continued;
}

void clip_key_set_tail_ms(uint32_t ms)
{
	tail_ms = ms;
}

uint32_t clip_key_tail_ms(void)
{
	return tail_ms;
}

/*
 * Copyright (c) 2026 The thenar authors
 * Copyright (c) 2021 Nordic Semiconductor ASA
 * SPDX-License-Identifier: Apache-2.0
 *
 * See mic_in.h. The set-up follows Zephyr's DMIC sample (samples/drivers/audio/dmic, Copyright (c) 2021 Nordic
 * Semiconductor ASA, Apache-2.0), which has an overlay for this board (the microphone's power switch on at boot, pdm0
 * enabled; app.overlay here).
 */

#include <errno.h>
#include <math.h>
#include <stdlib.h>

#include <zephyr/audio/dmic.h>
#include <zephyr/device.h>
#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>

#include "mic_in.h"

LOG_MODULE_REGISTER(mic_in, LOG_LEVEL_INF);

#define RATE_HZ      16000
#define BLOCK_BYTES  (MIC_IN_BLOCK_SAMPLES * sizeof(int16_t))
#define BLOCK_COUNT  8
#define READ_WAIT_MS 100
#define MIC_STACK    1536
#define MIC_PRIO     6 /* the blocks must be read on time; the work done with each is small */

static const struct device *const dmic = DEVICE_DT_GET(DT_NODELABEL(pdm0));

K_MEM_SLAB_DEFINE_STATIC(blocks, BLOCK_BYTES, BLOCK_COUNT, 4);

static atomic_ptr_t sink;
static atomic_t running;
static K_SEM_DEFINE(started, 0, 1);
static struct mic_in_stats stats;

/* Clean-up of the raw signal (MEASURED 2026-12-05 with the benchmark): it wanders slowly (84% of one window's energy
 * below 100 Hz), starts with a thump (a full-scale sample in the first blocks), and is 11 to 14 dB quieter than the
 * remote's at the same distance. So: a 100 Hz second-order high-pass, a gain ("micgain"), and the first blocks after a
 * start dropped.
 */
#define SKIP_BLOCKS 5 /* 100 ms */
static int gain_db = 12;
static float gain = 3.98f;
static uint32_t skip;
static float hp_x1, hp_x2, hp_y1, hp_y2;
/* Butterworth high-pass, 100 Hz at 16 kHz (RBJ cookbook, Q 0.7071), normalised by a0. */
#define HP_B0 0.97261f
#define HP_B1 (-1.94523f)
#define HP_B2 0.97261f
#define HP_A1 (-1.94448f)
#define HP_A2 0.94598f
static int16_t cleaned[MIC_IN_BLOCK_SAMPLES];

static size_t clean(const int16_t *in, size_t n)
{
	n = MIN(n, (size_t)MIC_IN_BLOCK_SAMPLES);
	for (size_t i = 0; i < n; i++) {
		float x = in[i];
		float y = HP_B0 * x + HP_B1 * hp_x1 + HP_B2 * hp_x2 - HP_A1 * hp_y1 - HP_A2 * hp_y2;

		hp_x2 = hp_x1;
		hp_x1 = x;
		hp_y2 = hp_y1;
		hp_y1 = y;
		y *= gain;
		cleaned[i] = y > 32767.0f ? 32767 : y < -32768.0f ? -32768 : (int16_t)y;
	}
	return n;
}

void mic_in_set_gain_db(int db)
{
	gain_db = CLAMP(db, 0, 30);
	gain = powf(10.0f, gain_db / 20.0f);
}

int mic_in_gain_db(void)
{
	return gain_db;
}

static void mic_thread(void *a, void *b, void *c)
{
	void *buf;
	size_t size;

	ARG_UNUSED(a);
	ARG_UNUSED(b);
	ARG_UNUSED(c);
	while (true) {
		if (!atomic_get(&running)) {
			k_sem_take(&started, K_FOREVER);
			continue;
		}
		if (dmic_read(dmic, 0, &buf, &size, READ_WAIT_MS) != 0) {
			stats.errors++;
			continue;
		}
		size_t n = clean(buf, size / sizeof(int16_t));
		mic_in_block_cb cb = (mic_in_block_cb)atomic_ptr_get(&sink);

		k_mem_slab_free(&blocks, buf);
		stats.blocks++;
		if (skip > 0) {
			skip--;
			continue;
		}
		for (size_t i = 0; i < n; i++) {
			int16_t m = cleaned[i] < 0 ? (cleaned[i] == INT16_MIN ? INT16_MAX : -cleaned[i]) : cleaned[i];

			if (m > stats.peak) {
				stats.peak = m;
			}
		}
		if (cb && atomic_get(&running)) {
			cb(cleaned, n);
		}
	}
}

K_THREAD_DEFINE(mic_tid, MIC_STACK, mic_thread, NULL, NULL, NULL, MIC_PRIO, 0, 0);

int mic_in_init(void)
{
	if (!device_is_ready(dmic)) {
		LOG_ERR("the board's microphone is not ready");
		return -ENODEV;
	}
	return 0;
}

int mic_in_start(mic_in_block_cb cb)
{
	struct pcm_stream_cfg stream = {
		.pcm_rate = RATE_HZ,
		.pcm_width = 16,
		.block_size = BLOCK_BYTES,
		.mem_slab = &blocks,
	};
	struct dmic_cfg cfg = {
		.io = {
			.min_pdm_clk_freq = 1000000,
			.max_pdm_clk_freq = 3500000,
			.min_pdm_clk_dc = 40,
			.max_pdm_clk_dc = 60,
		},
		.streams = &stream,
		.channel = {
			.req_num_streams = 1,
			.req_num_chan = 1,
		},
	};
	int err;

	atomic_ptr_set(&sink, cb);
	if (atomic_get(&running)) {
		return 0;
	}
	cfg.channel.req_chan_map_lo = dmic_build_channel_map(0, 0, PDM_CHAN_LEFT);
	err = dmic_configure(dmic, &cfg);
	if (!err) {
		err = dmic_trigger(dmic, DMIC_TRIGGER_START);
	}
	if (err) {
		LOG_ERR("the board's microphone did not start (%d)", err);
		atomic_ptr_set(&sink, NULL);
		return err;
	}
	stats.peak = 0;
	skip = SKIP_BLOCKS;
	hp_x1 = hp_x2 = hp_y1 = hp_y2 = 0.0f;
	atomic_set(&running, 1);
	k_sem_give(&started);
	return 0;
}

void mic_in_stop(void)
{
	if (!atomic_cas(&running, 1, 0)) {
		return;
	}
	atomic_ptr_set(&sink, NULL);
	dmic_trigger(dmic, DMIC_TRIGGER_STOP);
}

bool mic_in_running(void)
{
	return atomic_get(&running) != 0;
}

void mic_in_get_stats(struct mic_in_stats *out)
{
	*out = stats;
}

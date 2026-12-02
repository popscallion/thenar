/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * The receiver's USB microphone: a buffer of decoded samples, handed to the host one 1 ms frame (16 samples) at each
 * USB start-of-frame, and silence whenever the buffer has nothing.
 *
 * The buffer holds 2 s. Audio from a press is kept until the host opens the microphone, which can take the dictation
 * app a moment after the key arrives, so the first syllable is not lost; it then plays through in order, a little late.
 */

#include <string.h>

#include <zephyr/device.h>
#include <zephyr/drivers/usb/usb_buf.h>
#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/spinlock.h>
#include <zephyr/usb/class/usbd_uac2.h>

#include "audio_out.h"

LOG_MODULE_REGISTER(audio_out, LOG_LEVEL_INF);

#define MIC_TERMINAL_ID   UAC2_ENTITY_ID(DT_NODELABEL(mic_to_usb))
#define SAMPLES_PER_FRAME (AUDIO_SAMPLE_RATE_HZ / 1000) /* a full-speed USB frame is 1 ms */
#define BYTES_PER_FRAME   (SAMPLES_PER_FRAME * sizeof(int16_t))
#define FRAME_BUFFERS     4

/* 2 s of audio. */
#define RING_SAMPLES (2 * AUDIO_SAMPLE_RATE_HZ)
/* Gather 40 ms at the start of a clip before playing, to ride out gaps between radio packets. */
#define GATHER_SAMPLES (AUDIO_SAMPLE_RATE_HZ / 25)

K_MEM_SLAB_DEFINE_STATIC(frame_slab, ROUND_UP(BYTES_PER_FRAME, UDC_BUF_GRANULARITY), FRAME_BUFFERS, UDC_BUF_ALIGN);

static int16_t ring[RING_SAMPLES];
static size_t head; /* next sample to play */
static size_t count; /* samples buffered */
static bool gathering;
static struct k_spinlock lock;
static volatile bool mic_open;
static struct audio_out_stats stats;

size_t audio_out_push(const int16_t *samples, size_t n)
{
	k_spinlock_key_t key = k_spin_lock(&lock);
	size_t room = RING_SAMPLES - count;
	size_t take = n < room ? n : room;

	for (size_t i = 0; i < take; i++) {
		ring[(head + count + i) % RING_SAMPLES] = samples[i];
	}
	count += take;
	stats.samples_in += take;
	stats.overflow_samples += n - take;
	k_spin_unlock(&lock, key);
	return take;
}

void audio_out_clip_start(void)
{
	k_spinlock_key_t key = k_spin_lock(&lock);

	gathering = true;
	k_spin_unlock(&lock, key);
}

void audio_out_clip_end(void)
{
	k_spinlock_key_t key = k_spin_lock(&lock);

	gathering = false;
	k_spin_unlock(&lock, key);
}

void audio_out_flush(void)
{
	k_spinlock_key_t key = k_spin_lock(&lock);

	head = 0;
	count = 0;
	gathering = false;
	k_spin_unlock(&lock, key);
}

size_t audio_out_buffered(void)
{
	return count;
}

bool audio_out_mic_open(void)
{
	return mic_open;
}

void audio_out_get_stats(struct audio_out_stats *out)
{
	k_spinlock_key_t key = k_spin_lock(&lock);

	*out = stats;
	k_spin_unlock(&lock, key);
}

static void terminal_update(const struct device *dev, uint8_t terminal, bool enabled, bool microframes,
			    void *user_data)
{
	ARG_UNUSED(dev);
	ARG_UNUSED(microframes);
	ARG_UNUSED(user_data);

	if (terminal == MIC_TERMINAL_ID) {
		mic_open = enabled;
		LOG_INF("microphone %s by the host", enabled ? "opened" : "closed");
	}
}

/* Fill one frame: buffered samples if there are any to play, silence for the rest. */
static void fill_frame(int16_t *frame)
{
	k_spinlock_key_t key = k_spin_lock(&lock);
	size_t take = 0;

	if (gathering && count >= GATHER_SAMPLES) {
		gathering = false;
	}
	if (!gathering) {
		take = count < SAMPLES_PER_FRAME ? count : SAMPLES_PER_FRAME;
		for (size_t i = 0; i < take; i++) {
			frame[i] = ring[(head + i) % RING_SAMPLES];
		}
		head = (head + take) % RING_SAMPLES;
		count -= take;
		stats.samples_out += take;
		if (take > 0 && take < SAMPLES_PER_FRAME) {
			stats.underrun_frames++;
		}
	}
	k_spin_unlock(&lock, key);
	memset(&frame[take], 0, (SAMPLES_PER_FRAME - take) * sizeof(int16_t));
}

static void start_of_frame(const struct device *dev, void *user_data)
{
	ARG_UNUSED(user_data);
	int16_t *frame;

	if (!mic_open) {
		return;
	}
	if (k_mem_slab_alloc(&frame_slab, (void **)&frame, K_NO_WAIT) != 0) {
		stats.frames_dropped++;
		return;
	}
	fill_frame(frame);
	if (usbd_uac2_send(dev, MIC_TERMINAL_ID, frame, BYTES_PER_FRAME) < 0) {
		k_mem_slab_free(&frame_slab, frame);
		stats.frames_dropped++;
	}
}

static void buffer_release(const struct device *dev, uint8_t terminal, void *buf, void *user_data)
{
	ARG_UNUSED(dev);
	ARG_UNUSED(terminal);
	ARG_UNUSED(user_data);

	k_mem_slab_free(&frame_slab, buf);
}

static const struct uac2_ops ops = {
	.sof_cb = start_of_frame,
	.terminal_update_cb = terminal_update,
	.buf_release_cb = buffer_release,
};

int audio_out_init(void)
{
	const struct device *uac2 = DEVICE_DT_GET(DT_NODELABEL(uac2_mic));

	if (!device_is_ready(uac2)) {
		LOG_ERR("USB audio device not ready");
		return -ENODEV;
	}
	usbd_uac2_set_ops(uac2, &ops, NULL);
	return 0;
}

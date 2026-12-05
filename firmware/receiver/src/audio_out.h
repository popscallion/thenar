/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 */

#ifndef SYNDACTYL_AUDIO_OUT_H_
#define SYNDACTYL_AUDIO_OUT_H_

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define AUDIO_SAMPLE_RATE_HZ 16000

/* Hook the buffer up to the USB microphone. Call before syndactyl_usb_enable(). Returns 0 on success. */
int audio_out_init(void);

/* A clip starts: playback waits until a little audio has gathered, to ride out radio jitter. */
void audio_out_clip_start(void);

/* The clip has ended: whatever is buffered plays out, with no more waiting to gather. */
void audio_out_clip_end(void);

/* Queue samples for the USB microphone. Returns how many were accepted; the rest did not fit. */
size_t audio_out_push(const int16_t *samples, size_t count);

/* Throw away everything buffered. */
void audio_out_flush(void);

/* Samples waiting to be played. */
size_t audio_out_buffered(void);

/* Whether the host has the microphone open now. */
bool audio_out_mic_open(void);

/* Called (from the USB stack's thread) when the host opens or closes the microphone. */
void audio_out_set_mic_listener(void (*listener)(bool open));

struct audio_out_stats {
	uint32_t samples_in;
	uint32_t samples_out;
	uint32_t overflow_samples;
	uint32_t underrun_frames;
	uint32_t frames_dropped;
};

void audio_out_get_stats(struct audio_out_stats *stats);

#endif

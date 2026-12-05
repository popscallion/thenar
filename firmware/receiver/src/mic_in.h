/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * The Sense's own microphone (an MSM261 PDM microphone on the board), captured at 16 kHz mono in 20 ms blocks and
 * handed to one consumer at a time: the benchmark (each block out of the data port beside the remote's audio) or the
 * fallback microphone (into the USB microphone while the computer listens with no remote press).
 */

#ifndef SYNDACTYL_MIC_IN_H_
#define SYNDACTYL_MIC_IN_H_

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define MIC_IN_BLOCK_SAMPLES 320 /* 20 ms at 16 kHz, the remote's frame length */

/* One block of samples, on the microphone's own thread. */
typedef void (*mic_in_block_cb)(const int16_t *pcm, size_t samples);

/* Check the microphone is there. Returns 0 on success. */
int mic_in_init(void);

/* Start capturing into cb, or, if already capturing, send the blocks to cb from now on. Returns 0 on success. */
int mic_in_start(mic_in_block_cb cb);

/* Stop capturing (the consumer gets no more blocks). */
void mic_in_stop(void);

bool mic_in_running(void);

/* The gain applied after the high-pass, 0 to 30 dB (12 by default). */
void mic_in_set_gain_db(int db);
int mic_in_gain_db(void);

struct mic_in_stats {
	uint32_t blocks;
	uint32_t errors;
	int16_t peak; /* the largest sample magnitude since the last start */
};

void mic_in_get_stats(struct mic_in_stats *stats);

#endif

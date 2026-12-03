/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * IMA ADPCM decoding: 4 bits a sample, the scheme the watch app (watch/Shared/IMAADPCM.swift) encodes with. The two must
 * stay in step: same tables, same rounding, low nibble first.
 */

#ifndef SYNDACTYL_ADPCM_H_
#define SYNDACTYL_ADPCM_H_

#include <stddef.h>
#include <stdint.h>

struct adpcm_state {
	int32_t predictor;
	int index;
};

/* Decode len bytes of codes into 2 * len samples, starting from *state, which is left at the end state. */
void adpcm_decode(struct adpcm_state *state, const uint8_t *codes, size_t len, int16_t *out);

#endif

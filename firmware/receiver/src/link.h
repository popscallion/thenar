/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 */

#ifndef SYNDACTYL_LINK_H_
#define SYNDACTYL_LINK_H_

#include <stdbool.h>
#include <stdint.h>

/* Start Bluetooth and advertise the watch link service. Returns 0 on success. */
int link_init(void);

/* Start advertising to the watch. Call after settings_load(): until then the board has no identity address, and
 * advertising fails (-EAGAIN).
 */
void link_start_advertising(void);

/* How long the key stays down after a clip's audio has played out, in ms. */
void link_set_tail_ms(uint32_t ms);
uint32_t link_tail_ms(void);

struct link_stats {
	bool connected;
	uint16_t att_mtu;
	uint32_t packets;
	uint32_t lost;
	uint32_t clips;
	uint32_t bad_packets;
	uint32_t last_clip_id;
	uint32_t test_bytes;
};

void link_get_stats(struct link_stats *stats);

#endif

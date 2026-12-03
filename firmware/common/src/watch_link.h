/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * The watch link: the Bluetooth LE service the watch test app writes its packets to, and what a clip does. Each board
 * supplies a sink saying where a clip's key and audio go (a USB keyboard and microphone, or a Bluetooth keyboard and a
 * serial port), and owns Bluetooth itself: enabling it, advertising, connections.
 */

#ifndef SYNDACTYL_WATCH_LINK_H_
#define SYNDACTYL_WATCH_LINK_H_

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include <zephyr/bluetooth/conn.h>
#include <zephyr/bluetooth/uuid.h>

/* 7E1A0001-5D3B-4C2E-9F6A-3B8C2D1E0A51 and its characteristics; see watch/Shared/LinkProtocol.swift. For advertising
 * data: BT_DATA_BYTES(BT_DATA_UUID128_ALL, WATCH_LINK_UUID(1)).
 */
#define WATCH_LINK_UUID(n) BT_UUID_128_ENCODE(0x7E1A0000 + (n), 0x5D3B, 0x4C2E, 0x9F6A, 0x3B8C2D1E0A51)

/* The audio the watch sends: 16 kHz mono, IMA ADPCM. */
#define WATCH_LINK_SAMPLE_RATE_HZ 16000

/* Bytes of decoder state at the start of each audio payload: predictor (i16), step index (u8), reserved. */
#define WATCH_LINK_AUDIO_STATE_SIZE 4

struct watch_link_sink {
	/* A clip starts (the key goes down right after). */
	void (*clip_start)(uint32_t clip_id);
	/* One audio packet: the payload as sent (decoder state, then 4-bit codes) and the same audio decoded. */
	void (*audio)(uint32_t clip_id, const uint8_t *payload, size_t len, const int16_t *pcm, size_t samples);
	/* Packets inside the clip were lost: this many samples of silence keep its timing. */
	void (*gap)(uint32_t clip_id, size_t samples);
	/* The clip has ended: a STOP, a new clip, or the watch disconnecting. */
	void (*clip_end)(uint32_t clip_id);
	/* Audio still on its way to the computer. The key comes up once this is 0 (or the wait runs out), then a tail. */
	size_t (*pending)(void);
	/* Throw away whatever is still pending: the wait ran out. */
	void (*flush)(void);
	/* Press or release the dictation key. Returns 0 on success. */
	int (*key)(bool down);
};

struct watch_link_stats {
	uint32_t packets;
	uint32_t lost;
	uint32_t clips;
	uint32_t bad_packets;
	uint32_t last_clip_id;
	uint32_t test_bytes;
};

/* Set the sink. Call once, before Bluetooth is enabled. Also sets up the board's clip key (clip_key.c) from the sink's
 * pending, flush and key, which other handhelds then share.
 */
void watch_link_init(const struct watch_link_sink *sink);

/* Tell the link a connection has ended: if it was the watch's, its clip ends as a STOP would end it. */
void watch_link_disconnected(struct bt_conn *conn);

/* Whether this connection is the one the watch writes from. */
bool watch_link_is_watch(struct bt_conn *conn);

/* How long the key stays down after a clip's audio has gone out, in ms (default 200). */
void watch_link_set_tail_ms(uint32_t ms);
uint32_t watch_link_tail_ms(void);

void watch_link_get_stats(struct watch_link_stats *stats);

/* Handle one packet as if the watch had written it: a test feeds a recording through the whole receiver this way. */
void watch_link_inject(const uint8_t *packet, size_t len);

#endif

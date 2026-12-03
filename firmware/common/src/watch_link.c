/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * The watch link over Bluetooth LE: the board is the peripheral, the watch app the central, writing packets without
 * response to one characteristic. Same service, characteristic and packets as the Mac test receiver
 * (watch/Shared/LinkProtocol.swift), so the watch app cannot tell them apart.
 *
 * A clip's START presses the key at once; its audio goes to the sink as it arrives; its STOP releases the key once the
 * sink has passed the clip's audio on, plus a short tail (clip_key.c). A dropped connection ends a clip as STOP would.
 */

#include <errno.h>
#include <string.h>

#include <zephyr/bluetooth/bluetooth.h>
#include <zephyr/bluetooth/conn.h>
#include <zephyr/bluetooth/gatt.h>
#include <zephyr/bluetooth/uuid.h>
#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/sys/byteorder.h>

#include "adpcm.h"
#include "clip_key.h"
#include "watch_link.h"

LOG_MODULE_REGISTER(watch_link, LOG_LEVEL_INF);

static const struct bt_uuid_128 service_uuid = BT_UUID_INIT_128(WATCH_LINK_UUID(1));
static const struct bt_uuid_128 packets_uuid = BT_UUID_INIT_128(WATCH_LINK_UUID(2));

enum packet_type {
	PKT_START = 0x01,
	PKT_AUDIO = 0x02,
	PKT_STOP = 0x03,
	PKT_PING = 0x04,
	PKT_TEST = 0x05,
	PKT_HELLO = 0x06,
};

#define HEADER_SIZE     3 /* type, sequence (u16) */
#define CODEC_IMA_ADPCM 1
#define MAX_PACKET      256
#define MAX_LOST_FILL   8 /* lost packets filled with silence; a longer gap is left out */

static const struct watch_link_sink *sink;
static struct bt_conn *watch_conn;
static struct watch_link_stats stats;
static bool clip_active;
static bool have_sequence;
static uint16_t next_sequence;
static uint32_t last_audio_samples;
/* Clip state is touched by the Bluetooth receive thread and by the system work queue. */
static K_MUTEX_DEFINE(clip_lock);

/* Call with clip_lock held. */
static void end_clip(const char *why)
{
	if (!clip_active) {
		return;
	}
	clip_active = false;
	sink->clip_end(stats.last_clip_id);
	clip_key_release();
	LOG_INF("clip %u ended (%s), %u pending", stats.last_clip_id, why, (unsigned int)sink->pending());
}

static void on_start(const uint8_t *p, uint16_t len)
{
	uint32_t clip_id;
	uint32_t rate;

	if (len < 9) {
		stats.bad_packets++;
		return;
	}
	clip_id = sys_get_le32(p);
	rate = sys_get_le32(p + 4);
	if (rate != WATCH_LINK_SAMPLE_RATE_HZ || p[8] != CODEC_IMA_ADPCM) {
		LOG_WRN("clip %u: unsupported audio (%u Hz, codec %u)", clip_id, rate, p[8]);
		stats.bad_packets++;
		return;
	}
	k_mutex_lock(&clip_lock, K_FOREVER);
	end_clip("new clip");
	clip_active = true;
	stats.clips++;
	stats.last_clip_id = clip_id;
	last_audio_samples = 0;
	sink->clip_start(clip_id);
	if (clip_key_press() != 0) {
		LOG_WRN("clip %u: the computer has not set up the keyboard", clip_id);
	}
	k_mutex_unlock(&clip_lock);
	LOG_INF("clip %u: key down", clip_id);
}

static void on_audio(const uint8_t *p, uint16_t len)
{
	static int16_t pcm[2 * MAX_PACKET];
	struct adpcm_state state;
	size_t codes;

	if (!clip_active) {
		return;
	}
	if (len < WATCH_LINK_AUDIO_STATE_SIZE) {
		stats.bad_packets++;
		return;
	}
	state.predictor = (int16_t)sys_get_le16(p);
	state.index = p[2] <= 88 ? p[2] : 88;
	codes = len - WATCH_LINK_AUDIO_STATE_SIZE;
	adpcm_decode(&state, p + WATCH_LINK_AUDIO_STATE_SIZE, codes, pcm);
	last_audio_samples = 2 * codes;
	sink->audio(stats.last_clip_id, p, len, pcm, 2 * codes);
}

/* Lost packets inside a clip become silence of the last packet's length, so the audio keeps its timing. */
static void fill_lost(uint16_t lost)
{
	uint16_t n = lost < MAX_LOST_FILL ? lost : MAX_LOST_FILL;

	if (!clip_active || last_audio_samples == 0) {
		return;
	}
	sink->gap(stats.last_clip_id, (size_t)n * last_audio_samples);
}

static ssize_t on_packet(struct bt_conn *conn, const struct bt_gatt_attr *attr, const void *buf, uint16_t len,
			 uint16_t offset, uint8_t flags)
{
	const uint8_t *p = buf;
	uint16_t sequence;

	ARG_UNUSED(attr);
	ARG_UNUSED(flags);

	if (conn != watch_conn) {
		/* The watch is whichever central writes packets; a new one starts its own sequence. No connection (NULL)
		 * means packets injected by hand for testing (watch_link_inject).
		 */
		if (watch_conn) {
			bt_conn_unref(watch_conn);
		}
		watch_conn = conn ? bt_conn_ref(conn) : NULL;
		have_sequence = false;
	}
	if (offset != 0 || len < HEADER_SIZE || len > MAX_PACKET) {
		stats.bad_packets++;
		return len;
	}
	stats.packets++;
	sequence = sys_get_le16(p + 1);
	if (have_sequence && sequence != next_sequence) {
		uint16_t lost = (uint16_t)(sequence - next_sequence);

		stats.lost += lost;
		if (p[0] == PKT_AUDIO) {
			fill_lost(lost);
		}
	}
	have_sequence = true;
	next_sequence = sequence + 1;

	switch (p[0]) {
	case PKT_START:
		on_start(p + HEADER_SIZE, len - HEADER_SIZE);
		break;
	case PKT_AUDIO:
		on_audio(p + HEADER_SIZE, len - HEADER_SIZE);
		break;
	case PKT_STOP:
		k_mutex_lock(&clip_lock, K_FOREVER);
		end_clip("stop");
		k_mutex_unlock(&clip_lock);
		break;
	case PKT_TEST:
		stats.test_bytes += len;
		break;
	case PKT_HELLO:
		if (len >= HEADER_SIZE + 7) {
			LOG_INF("watch link ready: %u ms to connect, %s, attempt %u", sys_get_le32(p + HEADER_SIZE),
				p[HEADER_SIZE + 4] ? "after a scan" : "reconnected", sys_get_le16(p + HEADER_SIZE + 5));
		}
		break;
	case PKT_PING:
		break;
	default:
		stats.bad_packets++;
		break;
	}
	return len;
}

BT_GATT_SERVICE_DEFINE(watch_link_service,
	BT_GATT_PRIMARY_SERVICE(&service_uuid),
	BT_GATT_CHARACTERISTIC(&packets_uuid.uuid, BT_GATT_CHRC_WRITE_WITHOUT_RESP, BT_GATT_PERM_WRITE, NULL, on_packet,
			       NULL),
);

void watch_link_init(const struct watch_link_sink *s)
{
	static struct clip_key_ops key_ops;

	sink = s;
	key_ops.pending = s->pending;
	key_ops.flush = s->flush;
	key_ops.key = s->key;
	clip_key_init(&key_ops);
}

void watch_link_disconnected(struct bt_conn *conn)
{
	if (conn != watch_conn) {
		return;
	}
	k_mutex_lock(&clip_lock, K_FOREVER);
	end_clip("disconnected");
	k_mutex_unlock(&clip_lock);
	bt_conn_unref(watch_conn);
	watch_conn = NULL;
	have_sequence = false;
}

bool watch_link_is_watch(struct bt_conn *conn)
{
	return conn != NULL && conn == watch_conn;
}

void watch_link_set_tail_ms(uint32_t ms)
{
	clip_key_set_tail_ms(ms);
}

uint32_t watch_link_tail_ms(void)
{
	return clip_key_tail_ms();
}

void watch_link_get_stats(struct watch_link_stats *out)
{
	*out = stats;
}

void watch_link_inject(const uint8_t *packet, size_t len)
{
	on_packet(NULL, NULL, packet, len, 0, 0);
}

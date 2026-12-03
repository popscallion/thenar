/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * The watch link over Bluetooth LE: the board is the peripheral, the watch app the central, writing packets without
 * response to one characteristic. Same service, characteristic and packets as the Mac test receiver
 * (watch/Shared/LinkProtocol.swift), so the watch app cannot tell them apart.
 *
 * A clip's START presses the key at once; its audio goes to the sink as it arrives; its STOP releases the key once the
 * sink has passed the clip's audio on, plus a short tail. A dropped connection ends a clip as STOP would.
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

/* After a STOP, wait at most this long for the sink to pass the audio on before releasing the key anyway. */
#define DRAIN_LIMIT_MS 3000
#define DRAIN_POLL_MS  5

static const struct watch_link_sink *sink;
static struct bt_conn *watch_conn;
static struct watch_link_stats stats;
static bool clip_active;
static bool have_sequence;
static uint16_t next_sequence;
static uint32_t last_audio_samples;
static uint32_t tail_ms = 200;
static int64_t drain_started;
static bool tail_running;
/* Clip state is touched by the Bluetooth receive thread and by the system work queue. */
static K_MUTEX_DEFINE(clip_lock);

static void release_key(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(release_work, release_key);

/* Release the key once the sink has passed the clip's audio on (or the wait has run out), then the tail. */
static void release_key(struct k_work *work)
{
	struct k_work_delayable *dwork = k_work_delayable_from_work(work);
	bool drained = sink->pending() == 0;
	bool timed_out = k_uptime_get() - drain_started > DRAIN_LIMIT_MS;

	k_mutex_lock(&clip_lock, K_FOREVER);
	if (clip_active) {
		k_mutex_unlock(&clip_lock);
		return; /* a new clip started meanwhile: its own STOP releases the key */
	}
	if (!tail_running) {
		if (!drained && !timed_out) {
			k_work_reschedule(dwork, K_MSEC(DRAIN_POLL_MS));
			k_mutex_unlock(&clip_lock);
			return;
		}
		if (!drained) {
			LOG_WRN("audio not collected within %d ms: dropped", DRAIN_LIMIT_MS);
			sink->flush();
		}
		tail_running = true;
		k_work_reschedule(dwork, K_MSEC(tail_ms));
		k_mutex_unlock(&clip_lock);
		return;
	}
	tail_running = false;
	sink->key(false);
	k_mutex_unlock(&clip_lock);
	LOG_INF("clip %u: key up", stats.last_clip_id);
}

/* Call with clip_lock held. */
static void end_clip(const char *why)
{
	if (!clip_active) {
		return;
	}
	clip_active = false;
	sink->clip_end(stats.last_clip_id);
	drain_started = k_uptime_get();
	tail_running = false;
	k_work_reschedule(&release_work, K_MSEC(DRAIN_POLL_MS));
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
	k_work_cancel_delayable(&release_work);
	tail_running = false;
	clip_active = true;
	stats.clips++;
	stats.last_clip_id = clip_id;
	last_audio_samples = 0;
	sink->clip_start(clip_id);
	if (sink->key(true) != 0) {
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
		/* The watch is whichever central writes packets; a new one starts its own sequence. */
		if (watch_conn) {
			bt_conn_unref(watch_conn);
		}
		watch_conn = bt_conn_ref(conn);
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
	sink = s;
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
	tail_ms = ms;
}

uint32_t watch_link_tail_ms(void)
{
	return tail_ms;
}

void watch_link_get_stats(struct watch_link_stats *out)
{
	*out = stats;
}

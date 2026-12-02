/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * The watch link over Bluetooth LE: this board is the peripheral, the watch app the central, writing packets without
 * response to one characteristic. Same service, characteristic and packets as the Mac test receiver
 * (watch/Shared/LinkProtocol.swift), so the watch app cannot tell the two apart.
 *
 * A clip's START presses F18 at once; its audio is decoded into the USB microphone's buffer; its STOP releases F18 once
 * the buffered audio has played out, plus a short tail. A dropped connection ends a clip as STOP would.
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
#include "audio_out.h"
#include "keyboard.h"
#include "link.h"

LOG_MODULE_REGISTER(link, LOG_LEVEL_INF);

/* 7E1A0001-5D3B-4C2E-9F6A-3B8C2D1E0A51 and its characteristics; see watch/Shared/LinkProtocol.swift. */
#define LINK_UUID(n) BT_UUID_128_ENCODE(0x7E1A0000 + (n), 0x5D3B, 0x4C2E, 0x9F6A, 0x3B8C2D1E0A51)
static const struct bt_uuid_128 service_uuid = BT_UUID_INIT_128(LINK_UUID(1));
static const struct bt_uuid_128 packets_uuid = BT_UUID_INIT_128(LINK_UUID(2));

enum packet_type {
	PKT_START = 0x01,
	PKT_AUDIO = 0x02,
	PKT_STOP = 0x03,
	PKT_PING = 0x04,
	PKT_TEST = 0x05,
	PKT_HELLO = 0x06,
};

#define HEADER_SIZE      3 /* type, sequence (u16) */
#define AUDIO_STATE_SIZE 4 /* predictor (i16), step index (u8), reserved */
#define CODEC_IMA_ADPCM  1
#define MAX_PACKET       256
#define MAX_LOST_FILL    8 /* lost packets filled with silence; a longer gap is left out */

/* After a STOP, wait at most this long for the host to play the buffered audio before releasing the key anyway. */
#define DRAIN_LIMIT_MS 3000
#define DRAIN_POLL_MS  5

static struct bt_conn *current;
static struct link_stats stats;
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

static void start_advertising(struct k_work *work);
static K_WORK_DEFINE(advertise_work, start_advertising);

static const struct bt_data ad[] = {
	BT_DATA_BYTES(BT_DATA_FLAGS, (BT_LE_AD_GENERAL | BT_LE_AD_NO_BREDR)),
	BT_DATA_BYTES(BT_DATA_UUID128_ALL, LINK_UUID(1)),
};

static const struct bt_data sd[] = {
	BT_DATA(BT_DATA_NAME_COMPLETE, CONFIG_BT_DEVICE_NAME, sizeof(CONFIG_BT_DEVICE_NAME) - 1),
};

/* Release F18 once the host has played the clip's audio (or the wait has run out), then the tail. */
static void release_key(struct k_work *work)
{
	struct k_work_delayable *dwork = k_work_delayable_from_work(work);
	bool drained = audio_out_buffered() == 0;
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
			LOG_WRN("audio not collected by the host within %d ms: dropped", DRAIN_LIMIT_MS);
			audio_out_flush();
		}
		tail_running = true;
		k_work_reschedule(dwork, K_MSEC(tail_ms));
		k_mutex_unlock(&clip_lock);
		return;
	}
	tail_running = false;
	keyboard_set(KEY_F18, false);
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
	audio_out_clip_end();
	drain_started = k_uptime_get();
	tail_running = false;
	k_work_reschedule(&release_work, K_MSEC(DRAIN_POLL_MS));
	LOG_INF("clip %u ended (%s), %u samples buffered", stats.last_clip_id, why, (unsigned int)audio_out_buffered());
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
	if (rate != AUDIO_SAMPLE_RATE_HZ || p[8] != CODEC_IMA_ADPCM) {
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
	audio_out_clip_start();
	if (keyboard_set(KEY_F18, true) != 0) {
		LOG_WRN("clip %u: the host has not set up the keyboard", clip_id);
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
	if (len < AUDIO_STATE_SIZE) {
		stats.bad_packets++;
		return;
	}
	state.predictor = (int16_t)sys_get_le16(p);
	state.index = p[2] <= 88 ? p[2] : 88;
	codes = len - AUDIO_STATE_SIZE;
	adpcm_decode(&state, p + AUDIO_STATE_SIZE, codes, pcm);
	last_audio_samples = 2 * codes;
	audio_out_push(pcm, 2 * codes);
}

/* Lost packets inside a clip become silence of the last packet's length, so the audio keeps its timing. */
static void fill_lost(uint16_t lost)
{
	static const int16_t silence[2 * MAX_PACKET];
	uint16_t n = lost < MAX_LOST_FILL ? lost : MAX_LOST_FILL;

	if (!clip_active || last_audio_samples == 0) {
		return;
	}
	for (uint16_t i = 0; i < n; i++) {
		audio_out_push(silence, last_audio_samples);
	}
}

static ssize_t on_packet(struct bt_conn *conn, const struct bt_gatt_attr *attr, const void *buf, uint16_t len,
			 uint16_t offset, uint8_t flags)
{
	const uint8_t *p = buf;
	uint16_t sequence;

	ARG_UNUSED(conn);
	ARG_UNUSED(attr);
	ARG_UNUSED(flags);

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

BT_GATT_SERVICE_DEFINE(link_service,
	BT_GATT_PRIMARY_SERVICE(&service_uuid),
	BT_GATT_CHARACTERISTIC(&packets_uuid.uuid, BT_GATT_CHRC_WRITE_WITHOUT_RESP, BT_GATT_PERM_WRITE, NULL, on_packet,
			       NULL),
);

static void on_mtu_updated(struct bt_conn *conn, uint16_t tx, uint16_t rx)
{
	ARG_UNUSED(conn);

	stats.att_mtu = MIN(tx, rx);
	LOG_INF("ATT MTU %u", stats.att_mtu);
}

static struct bt_gatt_cb gatt_callbacks = {
	.att_mtu_updated = on_mtu_updated,
};

static void on_connected(struct bt_conn *conn, uint8_t err)
{
	struct bt_conn_info info;

	if (err) {
		LOG_WRN("connection failed (0x%02x)", err);
		return;
	}
	current = bt_conn_ref(conn);
	stats.connected = true;
	have_sequence = false;
	if (bt_conn_get_info(conn, &info) == 0) {
		LOG_INF("watch connected, interval %u us", info.le.interval_us);
	}
}

static void on_disconnected(struct bt_conn *conn, uint8_t reason)
{
	LOG_INF("watch disconnected (0x%02x)", reason);
	k_mutex_lock(&clip_lock, K_FOREVER);
	end_clip("disconnected");
	k_mutex_unlock(&clip_lock);
	stats.connected = false;
	stats.att_mtu = 0;
	if (current) {
		bt_conn_unref(current);
		current = NULL;
	}
}

static void on_param_updated(struct bt_conn *conn, uint16_t interval, uint16_t latency, uint16_t timeout)
{
	ARG_UNUSED(conn);

	LOG_INF("connection interval %u.%02u ms, latency %u, timeout %u ms", interval * 125 / 100, interval * 125 % 100,
		latency, timeout * 10);
}

/* Connectable advertising stops when a central connects: start it again once the connection object is free. */
static void on_recycled(void)
{
	k_work_submit(&advertise_work);
}

BT_CONN_CB_DEFINE(conn_callbacks) = {
	.connected = on_connected,
	.disconnected = on_disconnected,
	.le_param_updated = on_param_updated,
	.recycled = on_recycled,
};

static void start_advertising(struct k_work *work)
{
	int err;

	ARG_UNUSED(work);
	err = bt_le_adv_start(BT_LE_ADV_CONN_FAST_1, ad, ARRAY_SIZE(ad), sd, ARRAY_SIZE(sd));
	if (err && err != -EALREADY) {
		LOG_ERR("advertising failed (%d)", err);
		return;
	}
	LOG_INF("advertising as \"%s\"", CONFIG_BT_DEVICE_NAME);
}

int link_init(void)
{
	int err = bt_enable(NULL);

	if (err) {
		LOG_ERR("Bluetooth init failed (%d)", err);
		return err;
	}
	bt_gatt_cb_register(&gatt_callbacks);
	k_work_submit(&advertise_work);
	return 0;
}

void link_set_tail_ms(uint32_t ms)
{
	tail_ms = ms;
}

uint32_t link_tail_ms(void)
{
	return tail_ms;
}

void link_get_stats(struct link_stats *out)
{
	*out = stats;
}

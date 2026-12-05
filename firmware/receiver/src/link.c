/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * Bluetooth for the USB receiver: one connection, the watch, advertising the watch link (../../common/src/watch_link.c).
 * The link's sink here is the USB device: a clip's audio goes into the USB microphone's buffer and its key is F18 on the
 * USB keyboard, released once the buffered audio has played out, plus the tail.
 */

#include <errno.h>

#include <zephyr/bluetooth/bluetooth.h>
#include <zephyr/bluetooth/conn.h>
#include <zephyr/bluetooth/gatt.h>
#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>

#include "audio_out.h"
#include "keyboard.h"
#include "link.h"
#include "remote.h"
#include "watch_link.h"

LOG_MODULE_REGISTER(link, LOG_LEVEL_INF);

static struct bt_conn *current;
static bool connected;
static uint16_t att_mtu;

static void start_advertising(struct k_work *work);
static K_WORK_DEFINE(advertise_work, start_advertising);

static const struct bt_data ad[] = {
	BT_DATA_BYTES(BT_DATA_FLAGS, (BT_LE_AD_GENERAL | BT_LE_AD_NO_BREDR)),
	BT_DATA_BYTES(BT_DATA_UUID128_ALL, WATCH_LINK_UUID(1)),
};

static const struct bt_data sd[] = {
	BT_DATA(BT_DATA_NAME_COMPLETE, CONFIG_BT_DEVICE_NAME, sizeof(CONFIG_BT_DEVICE_NAME) - 1),
};

/* --- The sink: the USB microphone and keyboard. ---------------------------------------------------------------- */

static void sink_clip_start(uint32_t clip_id)
{
	ARG_UNUSED(clip_id);
	audio_out_clip_start();
}

static void sink_audio(uint32_t clip_id, const uint8_t *payload, size_t len, const int16_t *pcm, size_t samples)
{
	ARG_UNUSED(clip_id);
	ARG_UNUSED(payload);
	ARG_UNUSED(len);
	audio_out_push(pcm, samples);
}

static void sink_gap(uint32_t clip_id, size_t samples)
{
	static const int16_t silence[256];

	ARG_UNUSED(clip_id);
	while (samples > 0) {
		size_t n = samples < ARRAY_SIZE(silence) ? samples : ARRAY_SIZE(silence);

		audio_out_push(silence, n);
		samples -= n;
	}
}

static void sink_clip_end(uint32_t clip_id)
{
	ARG_UNUSED(clip_id);
	audio_out_clip_end();
}

/* The clip key for both handhelds: the dictation key, or Right Command with the remote's layer held (remote.c). */
static int sink_key(bool down)
{
	return remote_clip_key(down);
}

static const struct watch_link_sink usb_sink = {
	.clip_start = sink_clip_start,
	.audio = sink_audio,
	.gap = sink_gap,
	.clip_end = sink_clip_end,
	.pending = remote_pending,
	.flush = audio_out_flush,
	.key = sink_key,
};

/* --- Connections and advertising. -------------------------------------------------------------------------------- */

static void on_mtu_updated(struct bt_conn *conn, uint16_t tx, uint16_t rx)
{
	ARG_UNUSED(conn);

	att_mtu = MIN(tx, rx);
	LOG_INF("ATT MTU %u", att_mtu);
}

static struct bt_gatt_cb gatt_callbacks = {
	.att_mtu_updated = on_mtu_updated,
};

/* The watch connects to this board; the board connects to the Siri Remote itself (remote.c). Only the first is this
 * file's.
 */
static bool is_watch(struct bt_conn *conn)
{
	struct bt_conn_info info;

	return bt_conn_get_info(conn, &info) == 0 && info.role == BT_CONN_ROLE_PERIPHERAL;
}

static void on_connected(struct bt_conn *conn, uint8_t err)
{
	struct bt_conn_info info;

	if (!is_watch(conn)) {
		return;
	}
	if (err) {
		LOG_WRN("connection failed (0x%02x)", err);
		return;
	}
	current = bt_conn_ref(conn);
	connected = true;
	if (bt_conn_get_info(conn, &info) == 0) {
		LOG_INF("watch connected, interval %u us", info.le.interval_us);
	}
}

static void on_disconnected(struct bt_conn *conn, uint8_t reason)
{
	if (conn != current) {
		return;
	}
	LOG_INF("watch disconnected (0x%02x)", reason);
	watch_link_disconnected(conn);
	connected = false;
	att_mtu = 0;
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
	int err;

	watch_link_init(&usb_sink);
	err = bt_enable(NULL);
	if (err) {
		LOG_ERR("Bluetooth init failed (%d)", err);
		return err;
	}
	bt_gatt_cb_register(&gatt_callbacks);
	return 0;
}

void link_start_advertising(void)
{
	k_work_submit(&advertise_work);
}

void link_set_tail_ms(uint32_t ms)
{
	watch_link_set_tail_ms(ms);
}

uint32_t link_tail_ms(void)
{
	return watch_link_tail_ms();
}

void link_get_stats(struct link_stats *out)
{
	struct watch_link_stats w;

	watch_link_get_stats(&w);
	out->connected = connected;
	out->att_mtu = att_mtu;
	out->packets = w.packets;
	out->lost = w.lost;
	out->clips = w.clips;
	out->bad_packets = w.bad_packets;
	out->last_clip_id = w.last_clip_id;
	out->test_bytes = w.test_bytes;
}

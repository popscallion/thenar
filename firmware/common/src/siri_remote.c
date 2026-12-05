/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * The 3rd-generation Siri Remote (A2854) over Bluetooth LE, with this board as the central. What the remote expects
 * comes from published work, not from Apple: SiriRemoteESP (github.com/Jakkumn/SiriRemoteESP, MIT), which runs the
 * same remote from an ESP32-S3, and the notes of two other projects that read its audio (siri-remote for Linux and
 * SayAll, both GPL-3.0, read for facts only; no code taken from them). None of it is tested on a remote from here yet.
 *
 *   Pairing: Just Works with bonding. The remote admits an unknown central only in its pairing mode (Back and Volume
 *     Up held about 5 s); its address then rotates, so later connections are made to its identity address.
 *   Set-up: Apple re-encrypts the link about 0.75 to 1.2 s after the first encryption; touching the GATT layer before
 *     that loses the press that woke the remote, so set-up waits for the second encryption change (or 2.5 s).
 *   Layout, found by discovery and never assumed (two remotes on different firmware differ by one handle): inside
 *     the HID service, the first three notifying Report characteristics are audio, buttons and touch, in handle order,
 *     and the first Report that does not notify takes an unlock write of F0 00 before buttons and audio flow. (The
 *     Linux project writes a single AF byte to every writable non-input Report instead; F0 00 is what the ESP32
 *     project uses on a microcontroller.) Apple's own service 8341F2B4-C013-4F04-8197-C4CDB42E26DC tells a real
 *     remote from another HID device.
 *   Buttons: a 2-byte little-endian bitmap; the Siri button is 0x0020.
 *   Audio: while the Siri button is held, notifications of up to 99 bytes: 2 unknown bytes, a 16-bit frame counter,
 *     the Opus frame's length, then the Opus frame (its TOC byte, 0xB8: CELT-only wideband, 20 ms, mono).
 *   Release: 100 to 160 ms of audio is still in flight when the button comes up; cutting it off loses the last
 *     syllable, so the clip ends only once no frame has arrived for 300 ms.
 *   Staying connected: after about 30 s disconnected, the press that wakes the remote arrives without saying which
 *     button it was. So the link stays up, at a 7.5 to 15 ms interval with peripheral latency 400 (the remote may
 *     sleep up to about 6 s between radio events, and a press still arrives within one interval).
 */

#include <errno.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

#include <zephyr/bluetooth/bluetooth.h>
#include <zephyr/bluetooth/conn.h>
#include <zephyr/bluetooth/gatt.h>
#include <zephyr/bluetooth/hci.h>
#include <zephyr/bluetooth/uuid.h>
#include <zephyr/kernel.h>
#include <zephyr/settings/settings.h>
#include <zephyr/sys/byteorder.h>

#include "clip_key.h"
#include "siri_remote.h"

#define BUTTON_SIRI 0x0020

#define AUDIO_MAX_PACKET   99
#define AUDIO_HEADER       5    /* bytes before the Opus frame */
#define AUDIO_SEQ_OFFSET   2
#define AUDIO_LEN_OFFSET   4
#define AUDIO_OPUS_TOC     0xB8

#define ENC_FALLBACK_MS    2500 /* run set-up anyway if the second encryption change has not come */
#define TAIL_QUIET_MS      300  /* a released clip ends once no frame has arrived for this long */
#define TAIL_LIMIT_MS      1000 /* ... or this long after the release, whichever comes first */
#define PAIRING_FLUSH_MS   1500 /* after a fresh bond, drop the presses the remote buffered during pairing */
#define RECONNECT_DELAY_MS 2000
#define PAIR_RSSI_MIN      -70  /* a remote in pairing mode is held near the board */
#define REJECT_MS          60000

#define MAX_CHRS 24

static const struct bt_uuid_128 apple_service_uuid =
	BT_UUID_INIT_128(BT_UUID_128_ENCODE(0x8341F2B4, 0xC013, 0x4F04, 0x8197, 0xC4CDB42E26DC));

static const struct siri_remote_sink *sink;
static struct siri_remote_stats stats;
static K_MUTEX_DEFINE(lock);

static bool have_addr;
static bool pairing; /* a pairing window is open */
static bt_addr_le_t remote_addr;
static struct bt_conn *remote_conn;
static bool fresh_bond;
static int enc_changes;
static bool setup_started;
static int64_t suppress_until;

static bt_addr_le_t rejected_addr;
static int64_t rejected_until;

/* The layout found by discovery. */
static uint16_t hid_start, hid_end;
static bool apple_found;
static struct {
	uint16_t decl;
	uint16_t value;
	uint8_t props;
	bool report;
} chrs[MAX_CHRS];
static int n_chrs;
static uint16_t audio_value, audio_end, button_value, button_end, touch_value, touch_end, magic_value;

static struct bt_gatt_exchange_params mtu_params;
static struct bt_gatt_discover_params discover_params;
static struct bt_gatt_discover_params ccc_discover_button, ccc_discover_audio, ccc_discover_touch;
static struct bt_gatt_subscribe_params sub_button, sub_audio, sub_touch;
static struct bt_gatt_write_params magic_write;
static const uint8_t magic_unlock[] = {0xF0, 0x00};

/* Clip state, touched by the Bluetooth receive thread (notifications) and the system work queue (tail timer). */
static bool siri_down;
static bool clip_open;
static uint32_t clip_id;
static bool paused;
static bool wait_release; /* after a pause: drop reports until every button is up */
static uint16_t last_buttons; /* the last report, dropped or not */
static int64_t released_at;
static int64_t last_frame_at;
static bool have_seq;
static uint16_t next_seq;

static void connect_step(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(connect_work, connect_step);
static void setup_begin(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(enc_fallback_work, setup_begin);
static void tail_step(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(tail_work, tail_step);
/* Notes when the remote's audio stops while the Siri button is still down (a time limit on the remote's side). */
static void stall_step(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(stall_work, stall_step);
#define STALL_MS 1000
static int64_t pressed_at;
static uint32_t clip_frames;
static bool stalled;      /* the stall note fired for this clip and no audio has come since */
static int64_t stalled_at;

/* Experiments past the remote's 60 s audio limit (siri_remote_set_capfix): what to try when its audio stops while Siri
 * is still held. 0 nothing; 1 the audio notifications off and on again (two writes to their CCC); 2 the unlock write
 * (F0 00) again; 3 off, unlock, on. Only the exact unlock bytes are ever written to that characteristic: the same
 * feature report is where an Apple TV stores learned IR codes in the remote.
 */
static int capfix;
static struct bt_gatt_write_params capfix_write;
static const uint8_t ccc_off[] = {0x00, 0x00};
static const uint8_t ccc_on[] = {0x01, 0x00};
enum capfix_op { OP_END, OP_CCC_OFF, OP_UNLOCK, OP_CCC_ON };
static const uint8_t capfix_plans[4][4] = {
	{OP_END}, {OP_CCC_OFF, OP_CCC_ON, OP_END}, {OP_UNLOCK, OP_END}, {OP_CCC_OFF, OP_UNLOCK, OP_CCC_ON, OP_END}};
static int capfix_mode, capfix_pos;
static void pair_window_end(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(pair_window_work, pair_window_end);

static void note(const char *fmt, ...) __printf_like(1, 2);

static void note(const char *fmt, ...)
{
	char text[96];
	va_list ap;

	if (!sink || !sink->note) {
		return;
	}
	va_start(ap, fmt);
	vsnprintf(text, sizeof(text), fmt, ap);
	va_end(ap);
	sink->note(text);
}

const char *siri_remote_state_name(enum siri_remote_state state)
{
	switch (state) {
	case SIRI_REMOTE_NONE:
		return "no remote paired";
	case SIRI_REMOTE_PAIRING:
		return "pairing (looking for a remote in pairing mode)";
	case SIRI_REMOTE_CONNECTING:
		return "connecting";
	case SIRI_REMOTE_SETTING_UP:
		return "setting up";
	case SIRI_REMOTE_READY:
		return "ready";
	}
	return "?";
}

/* --- The remote's address, kept across resets. ------------------------------------------------------------------ */

static int settings_set(const char *name, size_t len, settings_read_cb read_cb, void *cb_arg)
{
	if (strcmp(name, "addr") != 0 || len != sizeof(remote_addr)) {
		return -ENOENT;
	}
	if (read_cb(cb_arg, &remote_addr, sizeof(remote_addr)) == sizeof(remote_addr)) {
		have_addr = true;
	}
	return 0;
}

SETTINGS_STATIC_HANDLER_DEFINE(syn_remote, "syn/remote", NULL, settings_set, NULL, NULL);

static void forget_addr(void)
{
	if (have_addr) {
		bt_unpair(BT_ID_DEFAULT, &remote_addr);
	}
	have_addr = false;
	stats.paired = false;
	settings_delete("syn/remote/addr");
}

/* --- Clips. ------------------------------------------------------------------------------------------------------ */

/* Call with the lock held. */
/* Past the remote's 60 s limit (it stops its audio after 3,000 frames, whatever the host does: MEASURED 2026-12-05,
 * three restart methods), one dictation spans presses: after a press of stitch_min_ms or more, the key stays down
 * stitch_window_ms longer, and a press in that time carries on the same dictation.
 */
static uint32_t stitch_min_ms = 50000;
static uint32_t stitch_window_ms = 2000;

static void end_clip(void)
{
	bool long_press;

	if (!clip_open) {
		return;
	}
	clip_open = false;
	siri_down = false;
	k_work_cancel_delayable(&tail_work);
	sink->clip_end(clip_id);
	long_press = released_at - pressed_at >= (int64_t)stitch_min_ms;
	clip_key_release_after(long_press ? stitch_window_ms : 0);
	if (long_press && stitch_window_ms) {
		note("a long press: press again within %u ms to carry on the same dictation", stitch_window_ms);
	}
}

static void tail_step(struct k_work *work)
{
	int64_t now = k_uptime_get();

	ARG_UNUSED(work);
	k_mutex_lock(&lock, K_FOREVER);
	if (clip_open && !siri_down) {
		if (now - last_frame_at >= TAIL_QUIET_MS || now - released_at >= TAIL_LIMIT_MS) {
			end_clip();
		} else {
			k_work_reschedule(&tail_work, K_MSEC(TAIL_QUIET_MS - (now - last_frame_at)));
		}
	}
	k_mutex_unlock(&lock);
}

static void capfix_send(void);

static void capfix_written(struct bt_conn *conn, uint8_t err, struct bt_gatt_write_params *params)
{
	ARG_UNUSED(conn);
	ARG_UNUSED(params);
	if (err) {
		note("capfix: step %d refused (ATT 0x%02x)", capfix_pos + 1, err);
	}
	capfix_pos++;
	capfix_send();
}

/* Send the plan's next write, or say it is done. */
static void capfix_send(void)
{
	uint8_t op = capfix_plans[capfix_mode][capfix_pos];
	const uint8_t *data;
	uint16_t handle;

	if (op == OP_END) {
		note("capfix %d: writes done", capfix_mode);
		return;
	}
	if (op == OP_UNLOCK) {
		data = magic_unlock;
		handle = magic_value;
	} else {
		data = op == OP_CCC_OFF ? ccc_off : ccc_on;
		handle = sub_audio.ccc_handle;
	}
	if (remote_conn == NULL || handle == 0) {
		note("capfix: no %s handle", op == OP_UNLOCK ? "unlock" : "audio CCC");
		return;
	}
	capfix_write.func = capfix_written;
	capfix_write.handle = handle;
	capfix_write.offset = 0;
	capfix_write.data = data;
	capfix_write.length = 2;
	if (bt_gatt_write(remote_conn, &capfix_write) != 0) {
		note("capfix: step %d not sent", capfix_pos + 1);
	}
}

static void stall_step(struct k_work *work)
{
	bool fix = false;

	ARG_UNUSED(work);
	k_mutex_lock(&lock, K_FOREVER);
	if (clip_open && siri_down) {
		note("no audio for %d ms while the Siri button is still down: clip %u, %u frames, %lld ms after the press",
		     STALL_MS, clip_id, clip_frames, last_frame_at - pressed_at);
		stalled = true;
		stalled_at = k_uptime_get();
		fix = capfix != 0;
	}
	k_mutex_unlock(&lock);
	if (fix) {
		capfix_mode = capfix;
		capfix_pos = 0;
		capfix_send();
	}
}

static void on_buttons(uint16_t buttons)
{
	bool down = (buttons & BUTTON_SIRI) != 0;

	k_mutex_lock(&lock, K_FOREVER);
	stats.buttons = buttons;
	if (down && !siri_down && sink->dictation_allowed && !sink->dictation_allowed()) {
		k_mutex_unlock(&lock);
		note("Siri ignored: the pocket lock is on");
		return;
	}
	if (down && !siri_down) {
		end_clip(); /* a clip still in its tail ends here */
		siri_down = true;
		clip_open = true;
		clip_id++;
		stats.clips++;
		stats.last_clip_id = clip_id;
		have_seq = false;
		last_frame_at = k_uptime_get();
		pressed_at = last_frame_at;
		clip_frames = 0;
		stalled = false;
		note("Siri down: clip %u", clip_id);
		k_work_reschedule(&stall_work, K_MSEC(STALL_MS));
		sink->clip_start(clip_id);
		if (clip_key_press() != 0) {
			note("Siri button down, but the key was not sent: is a computer connected?");
		} else if (clip_key_continued()) {
			note("carrying on the last dictation: clip %u", clip_id);
		}
	} else if (!down && siri_down) {
		siri_down = false;
		released_at = k_uptime_get();
		k_work_cancel_delayable(&stall_work);
		note("Siri up: clip %u, held %lld ms, %u frames", clip_id, released_at - pressed_at, clip_frames);
		k_work_reschedule(&tail_work, K_MSEC(TAIL_QUIET_MS));
	}
	k_mutex_unlock(&lock);
}

static void on_audio(const uint8_t *data, uint16_t len)
{
	uint8_t opus_len;
	uint16_t seq;

	if (len < AUDIO_HEADER + 1 || len > AUDIO_MAX_PACKET || data[AUDIO_HEADER] != AUDIO_OPUS_TOC) {
		stats.bad_frames++;
		return;
	}
	opus_len = data[AUDIO_LEN_OFFSET];
	if (opus_len < 1 || AUDIO_HEADER + opus_len > len) {
		stats.bad_frames++;
		return;
	}
	seq = sys_get_le16(data + AUDIO_SEQ_OFFSET);
	k_mutex_lock(&lock, K_FOREVER);
	if (clip_open) {
		if (have_seq && seq != next_seq) {
			stats.lost_frames += (uint16_t)(seq - next_seq);
		}
		if (!have_seq || stalled) {
			/* The first frame of a clip, or the first after a stall: its sequence number and the two header bytes
			 * one decoder calls a stream or session id, to see whether audio came back as a new stream.
			 */
			note("clip %u: %s frame seq %u, header %02x %02x", clip_id, stalled ? "first new" : "first", seq,
			     data[0], data[1]);
			if (stalled) {
				note("audio back %lld ms after the stall note, %u frames so far", k_uptime_get() - stalled_at,
				     clip_frames);
				stalled = false;
			}
		}
		have_seq = true;
		next_seq = seq + 1;
		last_frame_at = k_uptime_get();
		stats.frames++;
		clip_frames++;
		if (siri_down) {
			k_work_reschedule(&stall_work, K_MSEC(STALL_MS));
		}
		sink->frame(clip_id, seq, data + AUDIO_HEADER, opus_len);
	}
	k_mutex_unlock(&lock);
}

static uint8_t on_notify(struct bt_conn *conn, struct bt_gatt_subscribe_params *params, const void *data,
			 uint16_t length)
{
	ARG_UNUSED(conn);

	if (data == NULL) {
		params->value_handle = 0;
		return BT_GATT_ITER_STOP;
	}
	if (params == &sub_button && length >= 2) {
		uint16_t buttons = sys_get_le16(data);
		bool drop;

		k_mutex_lock(&lock, K_FOREVER);
		last_buttons = buttons;
		if (wait_release && !paused && buttons == 0) {
			wait_release = false;
		}
		drop = k_uptime_get() < suppress_until || paused || wait_release;
		k_mutex_unlock(&lock);
		if (sink != NULL && sink->buttons != NULL) {
			sink->buttons(buttons, drop);
		}
		if (!drop) {
			on_buttons(buttons);
		}
		return BT_GATT_ITER_CONTINUE;
	}
	if (k_uptime_get() < suppress_until) {
		return BT_GATT_ITER_CONTINUE;
	}
	if (params == &sub_audio) {
		on_audio(data, length);
	} else if (params == &sub_touch && !paused && sink != NULL && sink->touch != NULL) {
		sink->touch(data, length);
	}
	return BT_GATT_ITER_CONTINUE;
}

/* --- Set-up after encryption: discovery, subscriptions, the unlock write, low-power link. ------------------------ */

static void setup_failed(const char *why)
{
	note("set-up failed: %s", why);
	if (remote_conn) {
		bt_conn_disconnect(remote_conn, BT_HCI_ERR_REMOTE_USER_TERM_CONN);
	}
}

/* --- The remote's battery: read by type (its Battery Service's level), when ready and every 10 minutes. ----------- */

#define BATTERY_EVERY_MIN 10

static struct bt_gatt_read_params battery_read;
static void battery_step(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(battery_work, battery_step);

static uint8_t on_battery(struct bt_conn *conn, uint8_t err, struct bt_gatt_read_params *params, const void *data,
			  uint16_t length)
{
	ARG_UNUSED(conn);
	ARG_UNUSED(params);

	if (err) {
		note("battery level not read (ATT 0x%02x)", err);
		return BT_GATT_ITER_STOP;
	}
	if (data && length >= 1) {
		uint8_t percent = MIN(((const uint8_t *)data)[0], 100);

		/* Every reading, not only changes: a long-term log then shows the reads going on while the level holds, so a
		 * gap in it means the receiver was off, not that nothing changed.
		 */
		stats.battery = percent;
		if (sink && sink->battery) {
			sink->battery(percent);
		}
	}
	return BT_GATT_ITER_STOP;
}

static void battery_step(struct k_work *work)
{
	ARG_UNUSED(work);
	if (remote_conn && stats.state == SIRI_REMOTE_READY) {
		memset(&battery_read, 0, sizeof(battery_read));
		battery_read.func = on_battery;
		battery_read.handle_count = 0;
		battery_read.by_uuid.uuid = BT_UUID_BAS_BATTERY_LEVEL;
		battery_read.by_uuid.start_handle = BT_ATT_FIRST_ATTRIBUTE_HANDLE;
		battery_read.by_uuid.end_handle = BT_ATT_LAST_ATTRIBUTE_HANDLE;
		if (bt_gatt_read(remote_conn, &battery_read) != 0) {
			note("battery level read not sent");
		}
	}
	k_work_reschedule(&battery_work, K_MINUTES(BATTERY_EVERY_MIN));
}

static void setup_ready(void)
{
	struct bt_le_conn_param param = BT_LE_CONN_PARAM_INIT(6, 12, 400, 1500);
	int err;

	if (fresh_bond) {
		suppress_until = k_uptime_get() + PAIRING_FLUSH_MS;
		remote_addr = *bt_conn_get_dst(remote_conn);
		have_addr = true;
		stats.paired = true;
		settings_save_one("syn/remote/addr", &remote_addr, sizeof(remote_addr));
		fresh_bond = false;
		pairing = false;
		k_work_cancel_delayable(&pair_window_work);
	}
	stats.state = SIRI_REMOTE_READY;
	k_work_reschedule(&battery_work, K_SECONDS(2));
	err = bt_conn_le_param_update(remote_conn, &param);
	note("ready: hold the Siri button to dictate%s", err ? " (low-power link not set)" : "");
}

static void on_touch_subscribed(struct bt_conn *conn, uint8_t err, struct bt_gatt_subscribe_params *params)
{
	ARG_UNUSED(conn);
	ARG_UNUSED(params);

	if (err) {
		note("touch subscription refused (ATT 0x%02x); buttons and audio still work", err);
	}
	setup_ready();
}

/* Touch is optional: if it cannot be had, the remote is still ready for buttons and audio. */
static void subscribe_touch(void)
{
	memset(&sub_touch, 0, sizeof(sub_touch));
	sub_touch.notify = on_notify;
	sub_touch.subscribe = on_touch_subscribed;
	sub_touch.value = BT_GATT_CCC_NOTIFY;
	sub_touch.value_handle = touch_value;
	sub_touch.ccc_handle = BT_GATT_AUTO_DISCOVER_CCC_HANDLE;
	sub_touch.end_handle = touch_end;
	sub_touch.disc_params = &ccc_discover_touch;
	atomic_set_bit(sub_touch.flags, BT_GATT_SUBSCRIBE_FLAG_VOLATILE);
	if (touch_value == 0 || bt_gatt_subscribe(remote_conn, &sub_touch) != 0) {
		note("touch subscription not sent; buttons and audio still work");
		setup_ready();
	}
}

static void on_audio_subscribed(struct bt_conn *conn, uint8_t err, struct bt_gatt_subscribe_params *params)
{
	ARG_UNUSED(conn);
	ARG_UNUSED(params);

	if (err) {
		setup_failed("audio subscription refused");
		return;
	}
	subscribe_touch();
}

static void subscribe_audio(void)
{
	int err;

	memset(&sub_audio, 0, sizeof(sub_audio));
	sub_audio.notify = on_notify;
	sub_audio.subscribe = on_audio_subscribed;
	sub_audio.value = BT_GATT_CCC_NOTIFY;
	sub_audio.value_handle = audio_value;
	sub_audio.ccc_handle = BT_GATT_AUTO_DISCOVER_CCC_HANDLE;
	sub_audio.end_handle = audio_end;
	sub_audio.disc_params = &ccc_discover_audio;
	atomic_set_bit(sub_audio.flags, BT_GATT_SUBSCRIBE_FLAG_VOLATILE);
	err = bt_gatt_subscribe(remote_conn, &sub_audio);
	if (err) {
		setup_failed("audio subscription not sent");
	}
}

static void on_magic_written(struct bt_conn *conn, uint8_t err, struct bt_gatt_write_params *params)
{
	ARG_UNUSED(conn);
	ARG_UNUSED(params);

	if (err) {
		note("unlock write refused (ATT 0x%02x); carrying on", err);
	}
	subscribe_audio();
}

static void on_button_subscribed(struct bt_conn *conn, uint8_t err, struct bt_gatt_subscribe_params *params)
{
	ARG_UNUSED(conn);
	ARG_UNUSED(params);

	if (err) {
		setup_failed("button subscription refused");
		return;
	}
	magic_write.func = on_magic_written;
	magic_write.handle = magic_value;
	magic_write.offset = 0;
	magic_write.data = magic_unlock;
	magic_write.length = sizeof(magic_unlock);
	if (bt_gatt_write(remote_conn, &magic_write) != 0) {
		note("unlock write not sent; carrying on");
		subscribe_audio();
	}
}

static void subscribe_buttons(void)
{
	memset(&sub_button, 0, sizeof(sub_button));
	sub_button.notify = on_notify;
	sub_button.subscribe = on_button_subscribed;
	sub_button.value = BT_GATT_CCC_NOTIFY;
	sub_button.value_handle = button_value;
	sub_button.ccc_handle = BT_GATT_AUTO_DISCOVER_CCC_HANDLE;
	sub_button.end_handle = button_end;
	sub_button.disc_params = &ccc_discover_button;
	atomic_set_bit(sub_button.flags, BT_GATT_SUBSCRIBE_FLAG_VOLATILE);
	if (bt_gatt_subscribe(remote_conn, &sub_button) != 0) {
		setup_failed("button subscription not sent");
	}
}

/* The end of a characteristic's attributes: the attribute before the next declaration, or the service's end. */
static uint16_t chr_end(int i)
{
	return i + 1 < n_chrs ? chrs[i + 1].decl - 1 : hid_end;
}

static uint8_t on_chr(struct bt_conn *conn, const struct bt_gatt_attr *attr, struct bt_gatt_discover_params *params)
{
	const struct bt_gatt_chrc *chrc;
	int notify_index = 0;

	ARG_UNUSED(conn);
	ARG_UNUSED(params);

	if (attr) {
		chrc = attr->user_data;
		if (n_chrs < MAX_CHRS) {
			chrs[n_chrs].decl = attr->handle;
			chrs[n_chrs].value = chrc->value_handle;
			chrs[n_chrs].props = chrc->properties;
			chrs[n_chrs].report = bt_uuid_cmp(chrc->uuid, BT_UUID_HIDS_REPORT) == 0;
			n_chrs++;
		}
		return BT_GATT_ITER_CONTINUE;
	}

	/* Discovery done: the first three notifying Reports are audio, buttons, touch; the first other Report unlocks. */
	audio_value = button_value = touch_value = magic_value = 0;
	for (int i = 0; i < n_chrs; i++) {
		if (!chrs[i].report) {
			continue;
		}
		if (chrs[i].props & BT_GATT_CHRC_NOTIFY) {
			if (notify_index == 0) {
				audio_value = chrs[i].value;
				audio_end = chr_end(i);
			} else if (notify_index == 1) {
				button_value = chrs[i].value;
				button_end = chr_end(i);
			} else if (notify_index == 2) {
				touch_value = chrs[i].value;
				touch_end = chr_end(i);
			}
			notify_index++;
		} else if (magic_value == 0) {
			magic_value = chrs[i].value;
		}
	}
	if (notify_index < 3 || magic_value == 0) {
		setup_failed("unexpected HID layout");
		return BT_GATT_ITER_STOP;
	}
	subscribe_buttons();
	return BT_GATT_ITER_STOP;
}

static uint8_t on_service(struct bt_conn *conn, const struct bt_gatt_attr *attr,
			  struct bt_gatt_discover_params *params)
{
	const struct bt_gatt_service_val *svc;
	int err;

	if (attr) {
		svc = attr->user_data;
		if (bt_uuid_cmp(svc->uuid, BT_UUID_HIDS) == 0 && hid_start == 0) {
			hid_start = attr->handle;
			hid_end = svc->end_handle;
		} else if (bt_uuid_cmp(svc->uuid, &apple_service_uuid.uuid) == 0) {
			apple_found = true;
		}
		return BT_GATT_ITER_CONTINUE;
	}

	if (hid_start == 0 || !apple_found) {
		/* Not a Siri Remote: some other HID device answered the pairing scan. */
		if (fresh_bond && remote_conn) {
			rejected_addr = *bt_conn_get_dst(remote_conn);
			rejected_until = k_uptime_get() + REJECT_MS;
			bt_unpair(BT_ID_DEFAULT, &rejected_addr);
		}
		setup_failed(hid_start == 0 ? "no HID service" : "not a Siri Remote (no Apple service)");
		return BT_GATT_ITER_STOP;
	}
	n_chrs = 0;
	memset(params, 0, sizeof(*params));
	params->func = on_chr;
	params->type = BT_GATT_DISCOVER_CHARACTERISTIC;
	params->start_handle = hid_start + 1;
	params->end_handle = hid_end;
	err = bt_gatt_discover(conn, params);
	if (err) {
		setup_failed("characteristic discovery not started");
	}
	return BT_GATT_ITER_STOP;
}

static void setup_begin(struct k_work *work)
{
	ARG_UNUSED(work);

	k_mutex_lock(&lock, K_FOREVER);
	if (!remote_conn || setup_started) {
		k_mutex_unlock(&lock);
		return;
	}
	setup_started = true;
	k_mutex_unlock(&lock);

	hid_start = hid_end = 0;
	apple_found = false;
	memset(&discover_params, 0, sizeof(discover_params));
	discover_params.func = on_service;
	discover_params.type = BT_GATT_DISCOVER_PRIMARY;
	discover_params.start_handle = BT_ATT_FIRST_ATTRIBUTE_HANDLE;
	discover_params.end_handle = BT_ATT_LAST_ATTRIBUTE_HANDLE;
	if (bt_gatt_discover(remote_conn, &discover_params) != 0) {
		setup_failed("service discovery not started");
	}
}

static void on_mtu(struct bt_conn *conn, uint8_t err, struct bt_gatt_exchange_params *params)
{
	ARG_UNUSED(params);

	if (err) {
		note("MTU exchange failed (ATT 0x%02x)", err);
	} else {
		note("ATT MTU %u", bt_gatt_get_mtu(conn));
	}
}

/* --- Connections. ------------------------------------------------------------------------------------------------ */

static void on_scan(const bt_addr_le_t *addr, int8_t rssi, uint8_t type, struct net_buf_simple *ad);

/* Back to scanning after a candidate turned out not to be a remote, or its connection failed. */
static void resume_pairing_scan(void)
{
	int err;

	stats.state = SIRI_REMOTE_PAIRING;
	err = bt_le_scan_start(BT_LE_SCAN_PASSIVE, on_scan);
	if (err && err != -EALREADY) {
		note("pairing scan not restarted (%d)", err);
	}
}

static bool is_remote(struct bt_conn *conn)
{
	return conn != NULL && conn == remote_conn;
}

static void on_connected(struct bt_conn *conn, uint8_t err)
{
	if (!is_remote(conn)) {
		return;
	}
	if (err) {
		bt_conn_unref(remote_conn);
		remote_conn = NULL;
		fresh_bond = false;
		if (pairing) {
			resume_pairing_scan();
		} else if (have_addr) {
			stats.state = SIRI_REMOTE_CONNECTING;
			k_work_reschedule(&connect_work, K_MSEC(RECONNECT_DELAY_MS));
		} else {
			stats.state = SIRI_REMOTE_NONE;
		}
		return;
	}
	stats.state = SIRI_REMOTE_SETTING_UP;
	enc_changes = 0;
	setup_started = false;
	note("connected; encrypting");
	mtu_params.func = on_mtu;
	bt_gatt_exchange_mtu(conn, &mtu_params);
	if (bt_conn_set_security(conn, BT_SECURITY_L2) != 0) {
		setup_failed("encryption not started");
	}
}

static void on_disconnected(struct bt_conn *conn, uint8_t reason)
{
	if (!is_remote(conn)) {
		return;
	}
	k_mutex_lock(&lock, K_FOREVER);
	end_clip();
	k_mutex_unlock(&lock);
	k_work_cancel_delayable(&enc_fallback_work);
	k_work_cancel_delayable(&battery_work);
	bt_conn_unref(remote_conn);
	remote_conn = NULL;
	fresh_bond = false;
	note("disconnected (0x%02x)", reason);
	if (sink && sink->disconnected) {
		sink->disconnected();
	}
	if (pairing) {
		resume_pairing_scan();
		return;
	}
	if (have_addr) {
		stats.state = SIRI_REMOTE_CONNECTING;
		k_work_reschedule(&connect_work, K_MSEC(RECONNECT_DELAY_MS));
	} else {
		stats.state = SIRI_REMOTE_NONE;
	}
}

static void on_security_changed(struct bt_conn *conn, bt_security_t level, enum bt_security_err err)
{
	ARG_UNUSED(level);

	if (!is_remote(conn)) {
		return;
	}
	if (err) {
		if (fresh_bond) {
			rejected_addr = *bt_conn_get_dst(conn);
			rejected_until = k_uptime_get() + 5000;
		}
		setup_failed(fresh_bond ? "pairing failed: is the remote in pairing mode?"
					: "encryption failed: the remote may have been paired elsewhere (remote pair)");
		return;
	}
	enc_changes++;
	if (enc_changes == 1) {
		k_work_reschedule(&enc_fallback_work, K_MSEC(ENC_FALLBACK_MS));
	} else {
		k_work_cancel_delayable(&enc_fallback_work);
		k_work_reschedule(&enc_fallback_work, K_NO_WAIT);
	}
}

BT_CONN_CB_DEFINE(siri_remote_conn_callbacks) = {
	.connected = on_connected,
	.disconnected = on_disconnected,
	.security_changed = on_security_changed,
};

static void connect_step(struct k_work *work)
{
	struct bt_conn_le_create_param create = BT_CONN_LE_CREATE_PARAM_INIT(
		BT_CONN_LE_OPT_NONE, BT_GAP_SCAN_FAST_INTERVAL, BT_GAP_SCAN_FAST_WINDOW);
	int err;

	ARG_UNUSED(work);
	if (!have_addr || remote_conn || pairing) {
		return;
	}
	stats.state = SIRI_REMOTE_CONNECTING;
	err = bt_conn_le_create(&remote_addr, &create, BT_LE_CONN_PARAM_DEFAULT, &remote_conn);
	if (err) {
		remote_conn = NULL;
		k_work_reschedule(&connect_work, K_MSEC(RECONNECT_DELAY_MS));
	}
}

/* --- Pairing scan. ----------------------------------------------------------------------------------------------- */

static bool ad_has_hid(struct bt_data *data, void *user_data)
{
	bool *found = user_data;

	if (data->type != BT_DATA_UUID16_ALL && data->type != BT_DATA_UUID16_SOME) {
		return true;
	}
	for (int i = 0; i + 1 < data->data_len; i += 2) {
		if (sys_get_le16(&data->data[i]) == BT_UUID_HIDS_VAL) {
			*found = true;
			return false;
		}
	}
	return true;
}

static void on_scan(const bt_addr_le_t *addr, int8_t rssi, uint8_t type, struct net_buf_simple *ad)
{
	struct bt_conn_le_create_param create = BT_CONN_LE_CREATE_PARAM_INIT(
		BT_CONN_LE_OPT_NONE, BT_GAP_SCAN_FAST_INTERVAL, BT_GAP_SCAN_FAST_INTERVAL);
	bool hid = false;

	if (!pairing || remote_conn || rssi < PAIR_RSSI_MIN) {
		return;
	}
	if (type != BT_GAP_ADV_TYPE_ADV_IND && type != BT_GAP_ADV_TYPE_ADV_DIRECT_IND) {
		return;
	}
	if (k_uptime_get() < rejected_until && bt_addr_le_eq(addr, &rejected_addr)) {
		return;
	}
	bt_data_parse(ad, ad_has_hid, &hid);
	if (!hid) {
		return;
	}
	if (bt_le_scan_stop() != 0) {
		return;
	}
	if (bt_conn_le_create(addr, &create, BT_LE_CONN_PARAM_DEFAULT, &remote_conn) != 0) {
		remote_conn = NULL;
		bt_le_scan_start(BT_LE_SCAN_PASSIVE, on_scan);
		return;
	}
	fresh_bond = true;
	note("found a HID device in pairing mode (RSSI %d): connecting", rssi);
}

static void pair_window_end(struct k_work *work)
{
	ARG_UNUSED(work);
	if (!pairing) {
		return;
	}
	if (remote_conn) {
		/* Mid-connection: give it until set-up ends, then the disconnect path decides. */
		k_work_reschedule(&pair_window_work, K_SECONDS(5));
		return;
	}
	bt_le_scan_stop();
	pairing = false;
	stats.state = SIRI_REMOTE_NONE;
	note("pairing window closed with no remote paired");
}

/* --- Public. ----------------------------------------------------------------------------------------------------- */

void siri_remote_start(const struct siri_remote_sink *s)
{
	sink = s;
	stats.battery = 0xFF;
	stats.paired = have_addr;
	stats.state = have_addr ? SIRI_REMOTE_CONNECTING : SIRI_REMOTE_NONE;
	if (have_addr) {
		k_work_reschedule(&connect_work, K_NO_WAIT);
	}
}

void siri_remote_pair(uint32_t window_s)
{
	int err;

	k_work_cancel_delayable(&connect_work);
	if (remote_conn) {
		bt_conn_disconnect(remote_conn, BT_HCI_ERR_REMOTE_USER_TERM_CONN);
	}
	forget_addr();
	pairing = true;
	stats.state = SIRI_REMOTE_PAIRING;
	err = bt_le_scan_start(BT_LE_SCAN_PASSIVE, on_scan);
	if (err && err != -EALREADY) {
		pairing = false;
		stats.state = SIRI_REMOTE_NONE;
		note("pairing scan not started (%d)", err);
		return;
	}
	k_work_reschedule(&pair_window_work, K_SECONDS(window_s));
	note("pairing for %u s: hold Back and Volume Up on the remote for about 5 s, next to the board", window_s);
}

void siri_remote_forget(void)
{
	k_work_cancel_delayable(&connect_work);
	k_work_cancel_delayable(&pair_window_work);
	if (pairing) {
		bt_le_scan_stop();
		pairing = false;
	}
	stats.state = SIRI_REMOTE_NONE;
	if (remote_conn) {
		bt_conn_disconnect(remote_conn, BT_HCI_ERR_REMOTE_USER_TERM_CONN);
	}
	forget_addr();
	note("forgotten");
}

void siri_remote_set_paused(bool on)
{
	k_mutex_lock(&lock, K_FOREVER);
	if (on == paused) {
		k_mutex_unlock(&lock);
		return;
	}
	paused = on;
	stats.paused = on;
	if (on) {
		end_clip(); /* the key comes up now: nobody is listening for the tail */
	} else {
		wait_release = last_buttons != 0;
	}
	k_mutex_unlock(&lock);
	note(on ? "paused: the computer is not listening" : "resumed");
}

void siri_remote_set_stitch(uint32_t window_ms, uint32_t min_ms)
{
	stitch_window_ms = MIN(window_ms, 10000);
	stitch_min_ms = min_ms;
	note("stitch: press again within %u ms after a press of %u ms or more", stitch_window_ms, stitch_min_ms);
}

void siri_remote_set_capfix(int mode)
{
	capfix = mode >= 0 && mode <= 3 ? mode : 0;
	note("capfix %d", capfix);
}

void siri_remote_get_stats(struct siri_remote_stats *out)
{
	*out = stats;
}

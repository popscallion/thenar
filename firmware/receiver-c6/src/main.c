/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * Receiver stand-in on an ESP32-C6, for testing the radio side until a board with a USB device controller is at hand.
 * The C6's USB port is fixed as a serial port, so it cannot be a USB microphone or keyboard. Instead:
 *   - the key: the board is also a Bluetooth LE keyboard the computer pairs with, and F18 goes down for each clip;
 *   - the audio: each clip goes out of the USB serial port as text lines, and a helper on the computer (host/) decodes
 *     them and plays them into a virtual audio device that the dictation app listens to.
 * Two centrals at once: the watch, on the watch link (../common/src/watch_link.c), and the computer, on the keyboard.
 * And the board is itself a central for a Siri Remote (../common/src/siri_remote.c): holding its Siri button is a clip,
 * its Opus frames going out as "SYN OPUS" lines.
 *
 * Console commands, one a line on the same serial port: "key tap [ms]", "key down", "key up", "tail [ms]", "stats",
 * "events [clear]", "hid ...", "host [S|all]", "touch [log on|off | NAME VALUE]", "remote pair [s]", "remote forget",
 * "remote capfix 0-3" (what to try when the remote's audio stops while Siri is held), "remote", "unpair" (forget every
 * bond, the remote's included). Answers come back as "SYN SAY ..." lines.
 */

#include <errno.h>
#include <stdlib.h>
#include <string.h>

#include <zephyr/bluetooth/bluetooth.h>
#include <zephyr/bluetooth/conn.h>
#include <zephyr/bluetooth/gatt.h>
#include <zephyr/bluetooth/uuid.h>
#include <zephyr/bluetooth/services/bas.h>
#include <zephyr/device.h>
#include <zephyr/drivers/gpio.h>
#include <zephyr/drivers/uart.h>
#include <zephyr/kernel.h>
#include <zephyr/settings/settings.h>
#include <zephyr/sys/sys_io.h>
#include <soc/usb_serial_jtag_reg.h>
#include <zephyr/sys/base64.h>

#include "clip_key.h"
#include "events.h"
#include "hog.h"
#include "keymap.h"
#include "touchpad.h"
#include "serial_out.h"
#include "siri_remote.h"
#include "watch_link.h"

#define COMMAND_STACK 2048
#define COMMAND_PRIO  7
#define COMMAND_MAX   512 /* room for an injected packet: "inject" and its base64 */

/* The centrals this board serves as a peripheral: the watch and the computer. Its own connection to a Siri Remote,
 * as central, does not count against them.
 */
#define PERIPHERAL_SLOTS 2
#define PAIR_WINDOW_S    120

static const struct device *const port = DEVICE_DT_GET(DT_CHOSEN(zephyr_console));
static atomic_t peripherals;

static void start_advertising(struct k_work *work);
static K_WORK_DEFINE(advertise_work, start_advertising);

/* Flags, keyboard appearance (0x03C1), the HID service and the watch link: 29 of 31 bytes. */
static const struct bt_data ad[] = {
	BT_DATA_BYTES(BT_DATA_FLAGS, (BT_LE_AD_GENERAL | BT_LE_AD_NO_BREDR)),
	BT_DATA_BYTES(BT_DATA_GAP_APPEARANCE, 0xC1, 0x03),
	BT_DATA_BYTES(BT_DATA_UUID16_ALL, BT_UUID_16_ENCODE(BT_UUID_HIDS_VAL)),
	BT_DATA_BYTES(BT_DATA_UUID128_ALL, WATCH_LINK_UUID(1)),
};

static const struct bt_data sd[] = {
	BT_DATA(BT_DATA_NAME_COMPLETE, CONFIG_BT_DEVICE_NAME, sizeof(CONFIG_BT_DEVICE_NAME) - 1),
};

/* --- The sink: Bluetooth keyboard and serial port. ---------------------------------------------------------------- */

static void sink_clip_start(uint32_t clip_id)
{
	serial_out_line("START %u %u", clip_id, WATCH_LINK_SAMPLE_RATE_HZ);
}

static void sink_audio(uint32_t clip_id, const uint8_t *payload, size_t len, const int16_t *pcm, size_t samples)
{
	ARG_UNUSED(pcm);
	ARG_UNUSED(samples);
	serial_out_audio(clip_id, payload, len);
}

static void sink_gap(uint32_t clip_id, size_t samples)
{
	serial_out_line("GAP %u %u", clip_id, (unsigned int)samples);
}

static void sink_clip_end(uint32_t clip_id)
{
	serial_out_line("STOP %u", clip_id);
}

/*
 * The dictation key: F18 or Right Option (a lone modifier), chosen with "key use" and kept across restarts. F18 until
 * the dictation app's shortcut moves back to Right Option.
 */
static uint8_t dictation_key = KEY_F18;

static const char *key_name(uint8_t usage)
{
	return usage == KEY_RIGHT_ALT ? "Right Option" : "F18";
}

static int key_setting_set(const char *name, size_t len, settings_read_cb read_cb, void *cb_arg)
{
	uint8_t value;

	if (strcmp(name, "pocket") == 0) {
		uint8_t on;

		if (len == sizeof(on) && read_cb(cb_arg, &on, sizeof(on)) == sizeof(on)) {
			keymap_restore_pocket(on != 0);
		}
		return 0;
	}
	if (strcmp(name, "host") == 0) {
		bt_addr_le_t host;

		if (len == sizeof(host) && read_cb(cb_arg, &host, sizeof(host)) == sizeof(host)) {
			hog_route(&host);
		}
		return 0;
	}
	if (strcmp(name, "key") != 0 || len != sizeof(value) || read_cb(cb_arg, &value, sizeof(value)) != sizeof(value)) {
		return -ENOENT;
	}
	if (value == KEY_F18 || value == KEY_RIGHT_ALT) {
		dictation_key = value;
	}
	return 0;
}

SETTINGS_STATIC_HANDLER_DEFINE(syndactyl, "syndactyl", NULL, key_setting_set, NULL, NULL);

/* The key this clip holds: Right Command (Raycast's dictate-to-AI) when Play/Pause was held as the layer at the press,
 * else the dictation key.
 */
static uint8_t clip_usage;

static int sink_key(bool down)
{
	if (down) {
		clip_usage = keymap_layer_held() ? KEY_RIGHT_GUI : dictation_key;
		serial_out_line("USE %s", clip_usage == KEY_RIGHT_GUI ? "L+siri.hold" : "siri.hold");
	}
	int err = hog_key(clip_usage ? clip_usage : dictation_key, down);

	if (err) {
		serial_out_line("SAY key %s not sent (%d): is a computer paired and connected?", down ? "down" : "up", err);
	}
	return err;
}

/* --- The Siri Remote's sink: the same serial port, its audio as Opus frames. -------------------------------------- */

static void remote_clip_start(uint32_t clip_id)
{
	serial_out_line("START %u %u opus", clip_id, SIRI_REMOTE_SAMPLE_RATE_HZ);
}

static void remote_frame(uint32_t clip_id, uint16_t seq, const uint8_t *opus, size_t len)
{
	serial_out_opus(clip_id, seq, opus, len);
}

static void remote_clip_end(uint32_t clip_id)
{
	serial_out_line("STOP %u", clip_id);
}

static void remote_note(const char *text)
{
	serial_out_line("SAY remote: %s", text);
	event_add("remote: %s", text);
}

/* "touch log on": every touch and button report goes out as a line with the board's uptime in ms, for working out the
 * touch surface's layout on this remote.
 */
static bool touch_log;

static void remote_buttons(uint16_t buttons, bool suppressed)
{
	event_add("buttons 0x%04x%s", buttons, suppressed ? " (dropped)" : "");
	if (!suppressed) {
		keymap_buttons(buttons);
		touchpad_buttons(buttons);
	}
	if (touch_log) {
		serial_out_line("SAY btn %lld 0x%04x%s", k_uptime_get(), buttons, suppressed ? " dropped" : "");
	}
}

static void say_status(void);
static bool usb_quiet; /* the USB bus is quiet (see the USB watch below) */

static int map_keys(uint8_t modifiers, uint8_t key)
{
	return hog_keys(modifiers, key);
}

static int map_mouse(uint8_t buttons)
{
	return hog_mouse(buttons);
}

static bool map_dictation_down(void)
{
	return hog_held() != 0;
}

static void map_note(const char *text)
{
	event_add("map: %s", text);
}

static void map_pocket_changed(bool on)
{
	uint8_t value = on;

	settings_save_one("syndactyl/pocket", &value, sizeof(value));
}

/* The usage log: one "SYN USE ..." line an action, kept by the helper (receiver-c6/host). */
static void map_use(const char *what)
{
	serial_out_line("USE %s", what);
}

static void pad_touch_done(int ms, int px, int scroll, int circle, bool drag)
{
	serial_out_line("USE touch %d ms %d px %d scroll %d circle%s", ms, px, scroll, circle, drag ? " drag" : "");
}

static int pad_move(int8_t dx, int8_t dy)
{
	return hog_mouse_motion(dx, dy, 0, 0);
}

static int pad_scroll(int8_t wheel, int8_t pan)
{
	return hog_mouse_motion(0, 0, wheel, pan);
}

static void pad_trace(const char *line)
{
	serial_out_line("SAY tp %lld %s", k_uptime_get(), line);
}

static const struct touchpad_output pad_output = {
	.move = pad_move,
	.scroll = pad_scroll,
	.trace = pad_trace,
	.touch_done = pad_touch_done,
};

static const struct keymap_output map_output = {
	.keys = map_keys,
	.mouse = map_mouse,
	.dictation_down = map_dictation_down,
	.status = say_status,
	.note = map_note,
	.pocket_changed = map_pocket_changed,
	.use = map_use,
};

static bool remote_dictation_allowed(void)
{
	return !keymap_pocket_locked();
}

static void remote_disconnected(void)
{
	keymap_reset();
}

/* The remote's battery becomes this board's own Battery Service level, which a Mac shows for the keyboard in its
 * Bluetooth menu: the remote's charge, with nothing installed on the Mac.
 */
static void remote_battery(uint8_t percent)
{
	bt_bas_set_battery_level(percent);
	event_add("remote battery %u%%", percent);
	serial_out_line("SAY remote battery %u%%", percent);
}

static void remote_touch(const uint8_t *data, uint16_t len)
{
	char hex[2 * 32 + 1];
	size_t n = MIN(len, 32);

	touchpad_frame(data, len);
	if (!touch_log) {
		return;
	}
	for (size_t i = 0; i < n; i++) {
		snprintf(hex + 2 * i, 3, "%02x", data[i]);
	}
	hex[2 * n] = '\0';
	serial_out_line("SAY tch %lld %u %s", k_uptime_get(), len, hex);
}

static const struct siri_remote_sink remote_sink = {
	.clip_start = remote_clip_start,
	.frame = remote_frame,
	.clip_end = remote_clip_end,
	.note = remote_note,
	.buttons = remote_buttons,
	.touch = remote_touch,
	.dictation_allowed = remote_dictation_allowed,
	.disconnected = remote_disconnected,
	.battery = remote_battery,
};

static const struct watch_link_sink serial_sink = {
	.clip_start = sink_clip_start,
	.audio = sink_audio,
	.gap = sink_gap,
	.clip_end = sink_clip_end,
	.pending = serial_out_pending,
	.flush = serial_out_flush,
	.key = sink_key,
};

/* --- Connections and advertising. -------------------------------------------------------------------------------- */

/* Whether a central (the watch or the computer) made this connection; the Siri Remote's connection is the board's own
 * and siri_remote.c handles it.
 */
static bool is_peripheral_link(struct bt_conn *conn)
{
	struct bt_conn_info info;

	return bt_conn_get_info(conn, &info) == 0 && info.role == BT_CONN_ROLE_PERIPHERAL;
}

static void on_connected(struct bt_conn *conn, uint8_t err)
{
	char addr[BT_ADDR_LE_STR_LEN];

	if (!is_peripheral_link(conn)) {
		return;
	}
	if (err) {
		serial_out_line("SAY connection failed (0x%02x)", err);
		event_add("computer link failed (0x%02x)", err);
		return;
	}
	bt_addr_le_to_str(bt_conn_get_dst(conn), addr, sizeof(addr));
	serial_out_line("SAY connected %s (%ld of %d)", addr, atomic_inc(&peripherals) + 1, PERIPHERAL_SLOTS);
	/* The 1M PHY only, for this link (see prj.conf): the central's requests for 2M are answered with 1M. */
	int phy_err = bt_conn_le_phy_update(conn, BT_CONN_LE_PHY_PARAM_1M);

	if (phy_err) {
		event_add("1M PHY not asked (%d)", phy_err);
	}
	event_add("central connected %s", addr);
	/* Advertising stops on a connection: keep advertising while there is room for the other central. */
	k_work_submit(&advertise_work);
}

static void on_param_updated(struct bt_conn *conn, uint16_t interval, uint16_t latency, uint16_t timeout)
{
	if (!is_peripheral_link(conn)) {
		return;
	}
	event_add("link interval %u x 1.25 ms, latency %u, timeout %u0 ms", interval, latency, timeout);
	serial_out_line("SAY link interval now %u.%02u ms, latency %u, timeout %u0 ms", interval * 125 / 100,
			interval * 125 % 100, latency, timeout);
}

static void on_phy_updated(struct bt_conn *conn, struct bt_conn_le_phy_info *param)
{
	if (!is_peripheral_link(conn)) {
		return;
	}
	event_add("link PHY tx %u rx %u", param->tx_phy, param->rx_phy);
	serial_out_line("SAY link PHY now tx %u rx %u (1 = 1M, 2 = 2M)", param->tx_phy, param->rx_phy);
}

static void on_disconnected(struct bt_conn *conn, uint8_t reason)
{
	char addr[BT_ADDR_LE_STR_LEN];

	if (!is_peripheral_link(conn)) {
		return;
	}
	bt_addr_le_to_str(bt_conn_get_dst(conn), addr, sizeof(addr));
	serial_out_line("SAY disconnected %s (0x%02x)%s", addr, reason, watch_link_is_watch(conn) ? ", the watch" : "");
	event_add("central disconnected %s (0x%02x)", addr, reason);
	keymap_reset();
	watch_link_disconnected(conn);
	atomic_dec(&peripherals);
}

static void on_security_changed(struct bt_conn *conn, bt_security_t level, enum bt_security_err err)
{
	if (!is_peripheral_link(conn)) {
		return;
	}
	if (err) {
		serial_out_line("SAY pairing failed (%d)", err);
	} else {
		serial_out_line("SAY link encrypted, level %d", level);
	}
}

static void on_recycled(void)
{
	k_work_submit(&advertise_work);
}

BT_CONN_CB_DEFINE(conn_callbacks) = {
	.connected = on_connected,
	.disconnected = on_disconnected,
	.security_changed = on_security_changed,
	.le_param_updated = on_param_updated,
	.le_phy_updated = on_phy_updated,
	.recycled = on_recycled,
};

static void on_pairing_complete(struct bt_conn *conn, bool bonded)
{
	ARG_UNUSED(conn);
	serial_out_line("SAY paired%s", bonded ? ", bonded" : "");
}

static void on_pairing_failed(struct bt_conn *conn, enum bt_security_err reason)
{
	ARG_UNUSED(conn);
	serial_out_line("SAY pairing failed (%d)", reason);
}

static struct bt_conn_auth_info_cb auth_info = {
	.pairing_complete = on_pairing_complete,
	.pairing_failed = on_pairing_failed,
};

static void start_advertising(struct k_work *work)
{
	int err;

	ARG_UNUSED(work);
	if (atomic_get(&peripherals) >= PERIPHERAL_SLOTS) {
		return;
	}
	err = bt_le_adv_start(BT_LE_ADV_CONN_FAST_1, ad, ARRAY_SIZE(ad), sd, ARRAY_SIZE(sd));
	if (err == -EALREADY) {
		return;
	}
	if (err) {
		serial_out_line("SAY advertising failed (%d)", err);
		return;
	}
	serial_out_line("SAY advertising as \"%s\"", CONFIG_BT_DEVICE_NAME);
}

/* --- Console commands. ------------------------------------------------------------------------------------------- */

/* "touch": "touch log on|off" prints every touch and button report; "touch NAME VALUE" tunes the touchpad (see
 * touchpad.h: gain, accel, step, angle, edge, cx, cy, invert, off); "touch" alone shows the tuning.
 */
static void touch_command(const char *arg)
{
	char tuning[320];
	char name[12];
	int value;

	if (arg && strncmp(arg, "log", 3) == 0) {
		touch_log = strcmp(arg, "log on") == 0;
		serial_out_line("SAY touch log %s", touch_log ? "on" : "off");
		return;
	}
	if (arg && sscanf(arg, "%11s %d", name, &value) == 2 && touchpad_set(name, value) != 0) {
		serial_out_line("SAY touch: no such setting or out of range: %s", arg);
		return;
	}
	touchpad_describe(tuning, sizeof(tuning));
	serial_out_line("SAY touch: %s", tuning);
}

/* "host": where keys go. "host" says; "host S" sends them to the central in slot S only (kept across restarts);
 * "host all" to every subscribed central.
 */
static void host_command(const char *arg)
{
	char addr[BT_ADDR_LE_STR_LEN];
	bt_addr_le_t host;

	if (arg && strcmp(arg, "all") == 0) {
		hog_route(NULL);
		settings_delete("syndactyl/host");
	} else if (arg) {
		struct bt_conn *conn = hog_peer(atoi(arg));

		if (conn == NULL) {
			serial_out_line("SAY host: no central in slot %s", arg);
			return;
		}
		host = *bt_conn_get_dst(conn);
		hog_route(&host);
		settings_save_one("syndactyl/host", &host, sizeof(host));
	}
	if (hog_routed(&host)) {
		bt_addr_le_to_str(&host, addr, sizeof(addr));
		serial_out_line("SAY host: keys go to %s only", addr);
	} else {
		serial_out_line("SAY host: keys go to every subscribed central");
	}
}

/* The status line, typed: Cmd+Space opens Raycast or Spotlight on a Mac (Search on an iPhone), then after a pause the
 * line is typed into its search box, never into the document. Lowercase letters, digits and ", " only (a US layout;
 * a percent sign set Raycast calculating, and the letters after it were lost).
 */
#define TYPE_OPEN_MS 600
#define TYPE_KEY_MS  30 /* slower than this, Raycast dropped letters while it redrew its results */

static char type_buf[48];
static int type_pos = -1; /* -1: idle; 0: Cmd+Space next */
static void type_step(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(type_work, type_step);

static void tap(uint8_t mods, uint8_t key)
{
	if (mods) {
		hog_keys(mods, 0);
	}
	hog_keys(mods, key);
	if (mods) {
		hog_keys(mods, 0);
	}
	hog_keys(0, 0);
}

static void type_step(struct k_work *work)
{
	ARG_UNUSED(work);
	if (type_pos < 0) {
		return;
	}
	if (type_pos == 0) {
		tap(0x08, 0x2C); /* Cmd+Space */
		type_pos = 1;
		k_work_reschedule(&type_work, K_MSEC(TYPE_OPEN_MS));
		return;
	}
	char c = type_buf[type_pos - 1];

	if (c == '\0') {
		type_pos = -1;
		return;
	}
	type_pos++;
	if (c >= 'a' && c <= 'z') {
		tap(0, 0x04 + (c - 'a'));
	} else if (c >= '1' && c <= '9') {
		tap(0, 0x1E + (c - '1'));
	} else if (c == '0') {
		tap(0, 0x27);
	} else if (c == ' ') {
		tap(0, 0x2C);
	} else if (c == ',') {
		tap(0, 0x36);
	} else if (c == '%') {
		tap(0x02, 0x22); /* Shift+5 */
	}
	k_work_reschedule(&type_work, K_MSEC(TYPE_KEY_MS));
}

static void type_status(const char *line)
{
	if (type_pos >= 0) {
		return; /* already typing one */
	}
	strncpy(type_buf, line, sizeof(type_buf) - 1);
	type_buf[sizeof(type_buf) - 1] = '\0';
	type_pos = 0;
	k_work_reschedule(&type_work, K_NO_WAIT);
}

static void say_status(void)
{
	struct siri_remote_stats r;
	char addr[BT_ADDR_LE_STR_LEN] = "all";
	bt_addr_le_t host;
	char line[48];
	static const char *const states[] = {"none", "pairing", "connecting", "setting up", "ready"};

	siri_remote_get_stats(&r);
	if (hog_routed(&host)) {
		bt_addr_le_to_str(&host, addr, sizeof(addr));
	}
	serial_out_line("SAY status: remote %s%s, battery %d%%, pocket lock %s, USB %s, keys to %s",
			siri_remote_state_name(r.state), r.paused ? " (paused)" : "", r.battery == 0xFF ? -1 : r.battery,
			keymap_pocket_locked() ? "on" : "off", usb_quiet ? "quiet" : "active", addr);
	event_add("status asked");
	if (r.battery == 0xFF) {
		snprintf(line, sizeof(line), "remote %s", states[r.state]);
	} else {
		snprintf(line, sizeof(line), "remote %u %s", r.battery, states[r.state]);
	}
	if (r.paused) {
		strncat(line, ", paused", sizeof(line) - strlen(line) - 1);
	}
	if (keymap_pocket_locked()) {
		strncat(line, ", lock on", sizeof(line) - strlen(line) - 1);
	}
	type_status(line);
}

/* "hid ..." test sends to one central, by slot: "hid" lists the slots; "hid key S USAGE [MODS] [MS]", "hid fn S [MS]",
 * "hid cons S USAGE [MS]", "hid click S [BUTTON]", "hid move S X Y", "hid scroll S N" (numbers in hex where they are
 * usages or modifier bits, else decimal). Each press is released after MS (default 100).
 */
static void hid_command(char *arg)
{
	char *words[6] = {0};
	int n = 0;
	char *save;

	for (char *w = arg ? strtok_r(arg, " ", &save) : NULL; w && n < 6; w = strtok_r(NULL, " ", &save)) {
		words[n++] = w;
	}
	if (n == 0) {
		for (int i = 0; i < 2; i++) {
			struct bt_conn *conn = hog_peer(i);
			char addr[BT_ADDR_LE_STR_LEN] = "empty";

			struct bt_conn_info info = {0};

			if (conn) {
				bt_addr_le_to_str(bt_conn_get_dst(conn), addr, sizeof(addr));
				bt_conn_get_info(conn, &info);
			}
			serial_out_line("SAY hid slot %d: %s%s, interval %u us, latency %u, timeout %u0 ms, PHY %u", i, addr,
					conn ? (hog_peer_subscribed(i) ? ", keyboard notifications on" : ", not subscribed") : "",
					info.le.interval_us, info.le.latency, info.le.timeout,
					conn && info.le.phy ? info.le.phy->tx_phy : 0);
		}
		return;
	}
	if (n < 2) {
		serial_out_line("SAY usage: hid | hid key S USAGE [MODS] [MS] | hid fn S [MS] | hid cons S USAGE [MS] | "
				"hid click S [BUTTON] | hid move S X Y | hid scroll S N | hid conn S MIN MAX [TIMEOUT]");
		return;
	}
	int slot = atoi(words[1]);
	int err;

	if (strcmp(words[0], "key") == 0 && n >= 3) {
		uint8_t usage = strtoul(words[2], NULL, 16);
		uint8_t mods = n >= 4 ? strtoul(words[3], NULL, 16) : 0;
		int ms = n >= 5 ? atoi(words[4]) : 100;

		err = hog_test_keyboard(slot, mods, false, usage);
		k_msleep(ms);
		hog_test_keyboard(slot, 0, false, 0);
		serial_out_line("SAY hid key 0x%02x mods 0x%02x to slot %d, %d ms: %d", usage, mods, slot, ms, err);
	} else if (strcmp(words[0], "fn") == 0) {
		int ms = n >= 3 ? atoi(words[2]) : 100;

		err = hog_test_keyboard(slot, 0, true, 0);
		k_msleep(ms);
		hog_test_keyboard(slot, 0, false, 0);
		serial_out_line("SAY hid fn to slot %d, %d ms: %d", slot, ms, err);
	} else if (strcmp(words[0], "cons") == 0 && n >= 3) {
		uint16_t usage = strtoul(words[2], NULL, 16);
		int ms = n >= 4 ? atoi(words[3]) : 100;

		err = hog_test_consumer(slot, usage);
		k_msleep(ms);
		hog_test_consumer(slot, 0);
		serial_out_line("SAY hid consumer 0x%03x to slot %d, %d ms: %d", usage, slot, ms, err);
	} else if (strcmp(words[0], "click") == 0) {
		int button = n >= 3 ? atoi(words[2]) : 1;

		err = hog_test_mouse(slot, BIT(CLAMP(button, 1, 5) - 1), 0, 0, 0, 0);
		k_msleep(80);
		hog_test_mouse(slot, 0, 0, 0, 0, 0);
		serial_out_line("SAY hid click button %d to slot %d: %d", button, slot, err);
	} else if (strcmp(words[0], "move") == 0 && n >= 4) {
		err = hog_test_mouse(slot, 0, CLAMP(atoi(words[2]), -127, 127), CLAMP(atoi(words[3]), -127, 127), 0, 0);
		serial_out_line("SAY hid move to slot %d: %d", slot, err);
	} else if (strcmp(words[0], "conn") == 0 && n >= 4) {
		/* Ask a central for a connection interval between MIN and MAX (units of 1.25 ms), peripheral latency 0,
		 * supervision timeout TIMEOUT (units of 10 ms, default 200 = 2 s); "hid" shows what it granted.
		 */
		struct bt_conn *conn = hog_peer(slot);
		struct bt_le_conn_param param = BT_LE_CONN_PARAM_INIT(atoi(words[2]), atoi(words[3]), 0,
								      n >= 5 ? atoi(words[4]) : 200);

		err = conn ? bt_conn_le_param_update(conn, &param) : -ENOTCONN;
		serial_out_line("SAY hid conn slot %d: asked %s..%s x 1.25 ms: %d", slot, words[2], words[3], err);
	} else if (strcmp(words[0], "scroll") == 0 && n >= 3) {
		err = hog_test_mouse(slot, 0, 0, 0, CLAMP(atoi(words[2]), -127, 127), 0);
		serial_out_line("SAY hid scroll to slot %d: %d", slot, err);
	} else {
		serial_out_line("SAY hid: unknown or incomplete");
	}
}

static void say_remote(void)
{
	struct siri_remote_stats r;

	siri_remote_get_stats(&r);
	serial_out_line("SAY remote: %s%s%s, buttons 0x%04x, clips %u (last %u), frames %u, lost %u, bad %u",
			siri_remote_state_name(r.state), r.paired ? " (paired)" : "", r.paused ? ", paused" : "", r.buttons,
			r.clips, r.last_clip_id, r.frames, r.lost_frames, r.bad_frames);
}

static void say_stats(void)
{
	struct watch_link_stats w;

	watch_link_get_stats(&w);
	serial_out_line("SAY centrals %ld of %d, keyboard %s, key %s %s, tail %u ms", atomic_get(&peripherals),
			PERIPHERAL_SLOTS, hog_subscribed() ? "subscribed" : "not subscribed", key_name(dictation_key),
			hog_held() ? "down" : "up", clip_key_tail_ms());
	serial_out_line("SAY watch: packets %u, lost %u, bad %u, clips %u (last %u), test bytes %u; serial dropped %u",
			w.packets, w.lost, w.bad_packets, w.clips, w.last_clip_id, w.test_bytes, serial_out_dropped());
	say_remote();
}

static void run_command(char *line)
{
	char *arg = strchr(line, ' ');
	long ms;

	if (arg) {
		*arg++ = '\0';
		while (*arg == ' ') {
			arg++;
		}
	}
	if (strcmp(line, "key") == 0 && arg) {
		if (strncmp(arg, "tap", 3) == 0) {
			ms = arg[3] == ' ' ? strtol(arg + 4, NULL, 10) : 120;
			if (ms < 1 || ms > 10000) {
				serial_out_line("SAY hold time must be 1 to 10000 ms");
				return;
			}
			if (hog_key(dictation_key, true) != 0) {
				serial_out_line("SAY keyboard not ready: pair the board with the computer first");
				return;
			}
			k_msleep(ms);
			hog_key(dictation_key, false);
			serial_out_line("SAY %s tapped, held %ld ms", key_name(dictation_key), ms);
		} else if (strcmp(arg, "down") == 0 || strcmp(arg, "up") == 0) {
			bool down = arg[0] == 'd';

			serial_out_line("SAY %s %s%s", key_name(dictation_key), arg,
					hog_key(dictation_key, down) == 0 ? "" : " not sent: not paired?");
		} else if (strcmp(arg, "use f18") == 0 || strcmp(arg, "use ropt") == 0) {
			uint8_t usage = arg[4] == 'f' ? KEY_F18 : KEY_RIGHT_ALT;

			hog_key(dictation_key, false);
			dictation_key = usage;
			settings_save_one("syndactyl/key", &usage, sizeof(usage));
			serial_out_line("SAY dictation key: %s (kept across restarts)", key_name(usage));
		} else {
			serial_out_line("SAY usage: key tap [ms] | key down | key up | key use f18 | key use ropt");
		}
	} else if (strcmp(line, "tail") == 0) {
		if (arg) {
			ms = strtol(arg, NULL, 10);
			if (ms < 0 || ms > 5000) {
				serial_out_line("SAY tail must be 0 to 5000 ms");
				return;
			}
			watch_link_set_tail_ms(ms);
		}
		serial_out_line("SAY tail %u ms", watch_link_tail_ms());
	} else if (strcmp(line, "inject") == 0 && arg) {
		/* A watch-link packet in base64, handled as if the watch had written it: for testing the whole receiver
		 * with a recording (the host tool's --inject). Silent unless the packet is malformed.
		 */
		static uint8_t packet[256];
		size_t len;

		if (base64_decode(packet, sizeof(packet), &len, (const uint8_t *)arg, strlen(arg)) != 0 || len == 0) {
			serial_out_line("SAY inject: bad base64");
			return;
		}
		watch_link_inject(packet, len);
	} else if (strcmp(line, "host") == 0) {
		host_command(arg);
	} else if (strcmp(line, "touch") == 0) {
		touch_command(arg);
	} else if (strcmp(line, "hid") == 0) {
		hid_command(arg);
	} else if (strcmp(line, "events") == 0) {
		if (arg && strcmp(arg, "clear") == 0) {
			events_clear();
			serial_out_line("SAY events cleared");
		} else {
			events_print();
		}
	} else if (strcmp(line, "stats") == 0) {
		say_stats();
	} else if (strcmp(line, "remote") == 0) {
		if (arg == NULL) {
			say_remote();
		} else if (strncmp(arg, "pair", 4) == 0) {
			long s = arg[4] == ' ' ? strtol(arg + 5, NULL, 10) : PAIR_WINDOW_S;

			siri_remote_pair(s >= 10 && s <= 600 ? (uint32_t)s : PAIR_WINDOW_S);
		} else if (strcmp(arg, "forget") == 0) {
			siri_remote_forget();
		} else if (strncmp(arg, "capfix ", 7) == 0) {
			siri_remote_set_capfix((int)strtol(arg + 7, NULL, 10));
		} else {
			serial_out_line("SAY usage: remote | remote pair [s] | remote forget | remote capfix 0-3");
		}
	} else if (strcmp(line, "unpair") == 0) {
		siri_remote_forget();
		serial_out_line("SAY unpair: %d", bt_unpair(BT_ID_DEFAULT, BT_ADDR_LE_ANY));
	} else if (line[0] != '\0') {
		serial_out_line("SAY commands: key tap [ms], key down, key up, key use f18|ropt, tail [ms], stats, "
				"events [clear], hid ..., host [S|all], touch [log on|off | NAME VALUE], remote pair [s], "
				"remote forget, remote capfix 0-3, remote, unpair, inject <base64>");
	}
}

static void command_reader(void *a, void *b, void *c)
{
	char line[COMMAND_MAX];
	size_t len = 0;
	unsigned char ch;

	ARG_UNUSED(a);
	ARG_UNUSED(b);
	ARG_UNUSED(c);
	while (true) {
		if (uart_poll_in(port, &ch) != 0) {
			k_msleep(10);
			continue;
		}
		if (ch == '\r' || ch == '\n') {
			line[len] = '\0';
			run_command(line);
			len = 0;
		} else if (len < sizeof(line) - 1) {
			line[len++] = (char)ch;
		}
	}
}

K_THREAD_DEFINE(command_tid, COMMAND_STACK, command_reader, NULL, NULL, NULL, COMMAND_PRIO, 0, 1000);

/*
 * Power the XIAO ESP32-C6's antenna switch and select its built-in antenna, before Bluetooth starts. Zephyr's board
 * code does this only in a late-init hook that an application cannot switch on (just the external-antenna option
 * selects it). Without it the radio ran on leakage alone: a remote touching the board read -47 to -60 dBm.
 */
static void antenna_on(void)
{
#if DT_NODE_HAS_STATUS_OKAY(DT_NODELABEL(rf_switch))
	const struct gpio_dt_spec enable = GPIO_DT_SPEC_GET(DT_NODELABEL(rf_switch), enable_gpios);
	const struct gpio_dt_spec select = GPIO_DT_SPEC_GET(DT_NODELABEL(rf_switch), select_gpios);

	if (gpio_is_ready_dt(&enable) && gpio_is_ready_dt(&select)) {
		gpio_pin_configure_dt(&enable, GPIO_OUTPUT_ACTIVE);
		gpio_pin_configure_dt(&select, GPIO_OUTPUT_INACTIVE); /* inactive: the built-in antenna */
	}
#endif
}

/* --- The USB bus: whether the computer is listening. -----------------------------------------------------------------
 * A computer sends a start-of-frame packet every millisecond on a working full-speed USB bus and stops when it suspends
 * the bus (asleep) or goes away. The C6's USB serial port keeps the number of the last one it saw; when that number
 * stops changing, the bus is quiet. The Bluetooth keyboard link is no help here: the Mac keeps it up while it sleeps.
 * While the bus is quiet the remote is paused (siri_remote_set_paused), but only once the bus has been seen working
 * since start: a board powered by a charger never pauses.
 */
#define USB_POLL_MS     50
#define USB_QUIET_POLLS 3 /* the frame number unchanged for 150 ms */

static void usb_watch_step(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(usb_watch, usb_watch_step);
static uint32_t usb_last_frame = UINT32_MAX;
static uint32_t usb_still;
static bool usb_seen_active;
static uint32_t usb_quiet_times;

static void usb_watch_step(struct k_work *work)
{
	ARG_UNUSED(work);
	uint32_t frame = sys_read32(USB_SERIAL_JTAG_FRAM_NUM_REG) & USB_SERIAL_JTAG_SOF_FRAME_INDEX;

	if (frame == usb_last_frame) {
		if (!usb_quiet && usb_seen_active && ++usb_still >= USB_QUIET_POLLS) {
			usb_quiet = true;
			usb_quiet_times++;
			event_add("USB bus quiet (frame %u)", frame);
			siri_remote_set_paused(true);
			keymap_reset();
		}
	} else {
		usb_still = 0;
		if (usb_last_frame != UINT32_MAX) {
			usb_seen_active = true;
		}
		if (usb_quiet) {
			usb_quiet = false;
			event_add("USB bus active again");
			siri_remote_set_paused(false);
			serial_out_line("SAY USB bus active again (it was quiet %u time(s) since start)", usb_quiet_times);
		}
		usb_last_frame = frame;
	}
	k_work_reschedule(&usb_watch, K_MSEC(USB_POLL_MS));
}

int main(void)
{
	antenna_on();
	int err;

	watch_link_init(&serial_sink);
	err = bt_enable(NULL);
	if (err) {
		serial_out_line("SAY Bluetooth init failed (%d)", err);
		return 0;
	}
	settings_load();
	bt_conn_auth_info_cb_register(&auth_info);
	serial_out_line("SAY receiver C6 up: Bluetooth keyboard (F18), watch link, Siri Remote; audio as SYN AUD and SYN "
			"OPUS lines");
	k_work_submit(&advertise_work);
	keymap_init(&map_output);
	touchpad_init(&pad_output);
	siri_remote_start(&remote_sink);
	k_work_schedule(&usb_watch, K_MSEC(USB_POLL_MS));
	return 0;
}

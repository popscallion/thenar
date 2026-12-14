/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * See remote.h. The wiring follows the ESP32-C6 stand-in's (receiver-c6/src/main.c), with USB in place of its
 * Bluetooth keyboard and serial audio: the Opus frames are decoded here instead of on the computer.
 */

#include <errno.h>
#include <stdlib.h>
#include <string.h>

#include <zephyr/bluetooth/conn.h>
#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/settings/settings.h>
#include <zephyr/shell/shell.h>
#include <zephyr/usb/usbd.h>

#include <opus.h>

#include "audio_out.h"
#include "data_out.h"
#include "hid_out.h"
#include "keymap.h"
#include "mic_in.h"
#include "remote.h"
#include "siri_remote.h"
#include "touchpad.h"
#include "usb_device.h"

LOG_MODULE_REGISTER(remote, LOG_LEVEL_INF);

#define PAIR_WINDOW_S   120
#define OPUS_MAX_PACKET 96
#define DECODER_BYTES   (24 * 1024) /* room for one mono decoder; checked at start */
/* libopus built with VAR_ARRAYS keeps its working arrays on this stack: it peaked at 9.8 KB over 1,827 frames of the
 * remote's audio (MEASURED 2026-12-05 with "opus"), so 8 KB would overflow; 16 KB leaves room.
 */
#define DECODE_STACK    (16 * 1024)
/* A higher number is a lower priority: below the Bluetooth receive thread (8), the console and the log (9), so a slow
 * decode cannot starve the radio or hide itself from the console.
 */
#define DECODE_PRIO     10
#define TYPE_OPEN_MS    600 /* after Cmd+Space, before typing the status line */
#define TYPE_KEY_MS     30

/* --- The dictation key. ---------------------------------------------------------------------------------------- */

/* Right Option (Raycast's dictation shortcut) or F18, chosen with "dictation use" and kept across restarts. */
static uint8_t dictation_key = KEY_RIGHT_ALT;
static uint8_t clip_usage;

int remote_clip_key(bool down)
{
	if (down) {
		clip_usage = keymap_layer_held() ? KEY_RIGHT_GUI : dictation_key;
		LOG_INF("USE %s", clip_usage == KEY_RIGHT_GUI ? "L+siri.hold" : "siri.hold");
	}
	return keyboard_set(clip_usage ? clip_usage : dictation_key, down);
}

static int settings_set(const char *name, size_t len, settings_read_cb read_cb, void *cb_arg)
{
	uint8_t value;

	if (len != sizeof(value) || read_cb(cb_arg, &value, sizeof(value)) != sizeof(value)) {
		return -EINVAL;
	}
	if (strcmp(name, "pocket") == 0) {
		keymap_restore_pocket(value != 0);
	} else if (strcmp(name, "key") == 0 && (value == KEY_F18 || value == KEY_RIGHT_ALT)) {
		dictation_key = value;
	}
	return 0;
}

SETTINGS_STATIC_HANDLER_DEFINE(syndactyl, "syndactyl", NULL, settings_set, NULL, NULL);

/* --- The remote's audio: Opus frames queued by the Bluetooth thread, decoded on a thread of their own. ------------ */

enum frame_kind { FRAME_AUDIO, FRAME_START, FRAME_END };

struct frame {
	uint8_t kind;
	uint8_t len;
	uint16_t seq;
	uint8_t data[OPUS_MAX_PACKET];
};

K_MSGQ_DEFINE(frames, sizeof(struct frame), 24, 4);

static uint8_t decoder_mem[DECODER_BYTES] __aligned(8);
static OpusDecoder *decoder;

static struct {
	uint32_t frames;
	uint32_t concealed; /* lost frames filled in by the decoder */
	uint32_t errors;
	uint32_t dropped;   /* frames the queue had no room for */
	uint32_t max_us;
	uint64_t total_us;
} opus_stats;

static void decode_one(const uint8_t *data, int len, int16_t *pcm)
{
	uint32_t start = k_cycle_get_32();
	int n = opus_decode(decoder, data, len, pcm, SIRI_REMOTE_FRAME_SAMPLES, 0);
	uint32_t us = k_cyc_to_us_floor32(k_cycle_get_32() - start);

	if (n < 0) {
		opus_stats.errors++;
		return;
	}
	opus_stats.frames++;
	opus_stats.total_us += us;
	opus_stats.max_us = MAX(opus_stats.max_us, us);
	audio_out_push(pcm, n);
}

static void decoder_thread(void *a, void *b, void *c)
{
	static int16_t pcm[SIRI_REMOTE_FRAME_SAMPLES];
	struct frame f;
	uint16_t next_seq = 0;
	bool have_seq = false;

	ARG_UNUSED(a);
	ARG_UNUSED(b);
	ARG_UNUSED(c);
	while (true) {
		k_msgq_get(&frames, &f, K_FOREVER);
		if (f.kind == FRAME_START) {
			opus_decoder_ctl(decoder, OPUS_RESET_STATE);
			have_seq = false;
			if (f.seq) {
				audio_out_flush(); /* what the board's own microphone left in the buffer */
			}
			audio_out_clip_start();
			continue;
		}
		if (f.kind == FRAME_END) {
			audio_out_clip_end();
			continue;
		}
		/* A gap in the remote's frame counter: let the decoder fill in up to three lost frames. */
		if (have_seq && f.seq != next_seq) {
			uint16_t lost = (uint16_t)(f.seq - next_seq);

			for (uint16_t i = 0; i < MIN(lost, 3); i++) {
				decode_one(NULL, 0, pcm);
				opus_stats.concealed++;
			}
		}
		have_seq = true;
		next_seq = f.seq + 1;
		decode_one(f.data, f.len, pcm);
	}
}

K_THREAD_STACK_DEFINE(decoder_stack, DECODE_STACK);
static struct k_thread decoder_tdata;

static void enqueue(uint8_t kind, uint16_t seq, const uint8_t *data, size_t len)
{
	struct frame f = {.kind = kind, .seq = seq, .len = MIN(len, OPUS_MAX_PACKET)};

	if (data) {
		memcpy(f.data, data, f.len);
	}
	if (k_msgq_put(&frames, &f, K_NO_WAIT) != 0) {
		opus_stats.dropped++;
	}
}

/* Audio still to go out, which the clip key waits for before it comes up. Only while the computer has the microphone
 * open: otherwise nothing takes the audio, and waiting held the key down for the clip key's 3 s limit after every
 * release (MEASURED 2026-12-05, when Raycast had lost its choice of this microphone and kept listening elsewhere).
 */
size_t remote_pending(void)
{
	if (!audio_out_mic_open()) {
		return 0;
	}
	return audio_out_buffered() + k_msgq_num_used_get(&frames) * SIRI_REMOTE_FRAME_SAMPLES;
}

/* --- The board's own microphone: the fallback, and the benchmark. ------------------------------------------------ */

/* The fallback (L's choice "a", 2026-12-05): when the computer opens the microphone with no remote press under way
 * (dictation started from its own keyboard), the board's microphone feeds the USB microphone instead of silence.
 * The benchmark: during each remote press, the remote's Opus frames and the board's microphone both go out of the data
 * port, recorded on the computer as two files for comparing the two microphones.
 */
static atomic_t clip_active;
static atomic_t onboard_live; /* the board's microphone is feeding the USB microphone */
static bool fallback = true;
static bool bench;
static uint32_t bench_clip;
static uint16_t bench_seq;

static void onboard_to_usb(const int16_t *pcm, size_t n)
{
	audio_out_push(pcm, n);
}

static void onboard_to_bench(const int16_t *pcm, size_t n)
{
	data_out_bytes("PCM", bench_clip, bench_seq++, (const uint8_t *)pcm, n * sizeof(int16_t));
}

static void on_mic(bool open)
{
	if (open && fallback && !atomic_get(&clip_active)) {
		if (mic_in_start(onboard_to_usb) == 0) {
			atomic_set(&onboard_live, 1);
			LOG_INF("fallback: the board's microphone feeds the USB microphone");
		}
	} else if (!open && atomic_cas(&onboard_live, 1, 0)) {
		mic_in_stop();
		LOG_INF("fallback: off");
	}
}

/* --- The remote's sink. ---------------------------------------------------------------------------------------- */

static uint8_t battery = 0xFF;

static void on_clip_start(uint32_t clip_id)
{
	bool was_onboard = atomic_cas(&onboard_live, 1, 0);

	atomic_set(&clip_active, 1);
	if (was_onboard) {
		mic_in_stop();
	}
	enqueue(FRAME_START, was_onboard ? 1 : 0, NULL, 0);
	if (bench) {
		bench_clip = clip_id;
		bench_seq = 0;
		data_out_line("SYN START %u %d opus", clip_id, SIRI_REMOTE_SAMPLE_RATE_HZ);
		mic_in_start(onboard_to_bench);
	}
}

static void on_frame(uint32_t clip_id, uint16_t seq, const uint8_t *opus, size_t len)
{
	enqueue(FRAME_AUDIO, seq, opus, len);
	if (bench) {
		data_out_bytes("OPUS", clip_id, seq, opus, len);
	}
}

static void on_clip_end(uint32_t clip_id)
{
	atomic_set(&clip_active, 0);
	enqueue(FRAME_END, 0, NULL, 0);
	if (bench) {
		mic_in_stop();
		data_out_line("SYN STOP %u", clip_id);
	}
}

static void on_note(const char *text)
{
	LOG_INF("remote: %s", text);
}

static void on_buttons(uint16_t buttons, bool suppressed)
{
	if (!suppressed) {
		keymap_buttons(buttons);
		touchpad_buttons(buttons);
	}
}

static bool on_dictation_allowed(void)
{
	return !keymap_pocket_locked();
}

static void on_battery(uint8_t percent)
{
	battery = percent;
	LOG_INF("remote battery %u%%", percent);
}

static const struct siri_remote_sink remote_sink = {
	.clip_start = on_clip_start,
	.frame = on_frame,
	.clip_end = on_clip_end,
	.note = on_note,
	.buttons = on_buttons,
	.touch = touchpad_frame,
	.dictation_allowed = on_dictation_allowed,
	.disconnected = keymap_reset,
	.battery = on_battery,
};

/* --- The status line: typed into Spotlight or Raycast's search (Cmd+Space), where it is read and thrown away. ------ */

static char type_buf[48];
static int type_pos = -1; /* -1: idle; 0: Cmd+Space next */
static void type_step(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(type_work, type_step);

static void tap(uint8_t mods, uint8_t key)
{
	if (mods) {
		hid_keys(mods, 0);
	}
	hid_keys(mods, key);
	if (mods) {
		hid_keys(mods, 0);
	}
	hid_keys(0, 0);
}

static void type_step(struct k_work *work)
{
	char c;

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
	c = type_buf[type_pos - 1];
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
	}
	k_work_reschedule(&type_work, K_MSEC(TYPE_KEY_MS));
}

static void status_line(char *line, size_t size)
{
	static const char *const states[] = {"none", "pairing", "connecting", "setting up", "ready"};
	struct siri_remote_stats r;

	siri_remote_get_stats(&r);
	if (r.battery == 0xFF) {
		snprintf(line, size, "remote %s", states[r.state]);
	} else {
		snprintf(line, size, "remote %u %s", r.battery, states[r.state]);
	}
	if (r.paused) {
		strncat(line, ", paused", size - strlen(line) - 1);
	}
	if (keymap_pocket_locked()) {
		strncat(line, ", lock on", size - strlen(line) - 1);
	}
}

static void type_status(void)
{
	if (type_pos >= 0) {
		return; /* already typing one */
	}
	status_line(type_buf, sizeof(type_buf));
	type_pos = 0;
	k_work_reschedule(&type_work, K_NO_WAIT);
}

/* --- The keymap and the touchpad. ------------------------------------------------------------------------------ */

static bool map_dictation_down(void)
{
	return keyboard_held() != 0;
}

static void map_note(const char *text)
{
	LOG_DBG("map: %s", text);
}

static void map_pocket_changed(bool on)
{
	uint8_t value = on;

	settings_save_one("syndactyl/pocket", &value, sizeof(value));
	LOG_INF("pocket lock %s", on ? "on" : "off");
}

static void map_use(const char *what)
{
	LOG_INF("USE %s", what);
}

/* For the computer's helper (mac/snap): Play/Pause held means the touchpad points freely. */
static void map_layer_changed(bool down)
{
	LOG_INF("layer %s", down ? "down" : "up");
}

static const struct keymap_output map_output = {
	.keys = hid_keys,
	.mouse = hid_mouse,
	.dictation_down = map_dictation_down,
	.status = type_status,
	.note = map_note,
	.pocket_changed = map_pocket_changed,
	.use = map_use,
	.layer_changed = map_layer_changed,
};

static int pad_move(int8_t dx, int8_t dy)
{
	return hid_mouse_motion(dx, dy, 0, 0);
}

static int pad_scroll(int8_t wheel, int8_t pan)
{
	return hid_mouse_motion(0, 0, wheel, pan);
}

static void pad_trace(const char *line)
{
	LOG_INF("tp %lld %s", k_uptime_get(), line);
}

/* "scroll 0" stays in the line: finger scrolling has gone, and the usage report reads the line's fields by name. */
static void pad_touch_done(int ms, int px, int circle, bool drag)
{
	LOG_INF("USE touch %d ms %d px 0 scroll %d circle%s", ms, px, circle, drag ? " drag" : "");
}

/* For the computer's helper: the thumb is on the pad (it ends at the "USE touch" line). */
static void pad_touch_start(void)
{
	LOG_INF("pad down");
}

static const struct touchpad_output pad_output = {
	.move = pad_move,
	.scroll = pad_scroll,
	.trace = pad_trace,
	.touch_done = pad_touch_done,
	.touch_start = pad_touch_start,
};

/* --- Pause while the computer has USB suspended (asleep). -------------------------------------------------------- */

void syndactyl_usb_event(const struct usbd_msg *msg)
{
	if (msg->type == USBD_MSG_SUSPEND) {
		keymap_reset();
		siri_remote_set_paused(true);
	} else if (msg->type == USBD_MSG_RESUME) {
		siri_remote_set_paused(false);
	}
}

/* --- Start. ---------------------------------------------------------------------------------------------------- */

int remote_init(void)
{
	int size = opus_decoder_get_size(1);
	int err;

	if (size <= 0 || size > (int)sizeof(decoder_mem)) {
		LOG_ERR("Opus decoder needs %d bytes, %u reserved", size, (unsigned int)sizeof(decoder_mem));
		return -ENOMEM;
	}
	decoder = (OpusDecoder *)decoder_mem;
	err = opus_decoder_init(decoder, SIRI_REMOTE_SAMPLE_RATE_HZ, 1);
	if (err != OPUS_OK) {
		LOG_ERR("Opus decoder init failed (%d)", err);
		return -EIO;
	}
	LOG_INF("Opus decoder: %d bytes", size);
	k_thread_create(&decoder_tdata, decoder_stack, K_THREAD_STACK_SIZEOF(decoder_stack), decoder_thread, NULL, NULL,
			NULL, DECODE_PRIO, 0, K_NO_WAIT);
	k_thread_name_set(&decoder_tdata, "opus");
	keymap_init(&map_output);
	touchpad_init(&pad_output);
	if (mic_in_init() != 0 || data_out_init() != 0) {
		fallback = false; /* no board microphone or data port: the rest still works */
	}
	audio_out_set_mic_listener(on_mic);
	siri_remote_start(&remote_sink);
	return 0;
}

/* --- Console commands. ----------------------------------------------------------------------------------------- */

static int cmd_remote(const struct shell *sh, size_t argc, char **argv)
{
	struct siri_remote_stats r;

	if (argc >= 2 && strcmp(argv[1], "pair") == 0) {
		long s = argc >= 3 ? strtol(argv[2], NULL, 10) : PAIR_WINDOW_S;

		siri_remote_pair(s >= 10 && s <= 600 ? (uint32_t)s : PAIR_WINDOW_S);
		return 0;
	}
	if (argc >= 2 && strcmp(argv[1], "forget") == 0) {
		siri_remote_forget();
		return 0;
	}
	if (argc >= 3 && strcmp(argv[1], "capfix") == 0) {
		siri_remote_set_capfix((int)strtol(argv[2], NULL, 10));
		return 0;
	}
	siri_remote_get_stats(&r);
	shell_print(sh, "remote %s%s%s, buttons 0x%04x, clips %u (last %u), frames %u, lost %u, bad %u, battery %d%%",
		    siri_remote_state_name(r.state), r.paired ? " (paired)" : "", r.paused ? " (paused)" : "", r.buttons,
		    r.clips, r.last_clip_id, r.frames, r.lost_frames, r.bad_frames, r.battery == 0xFF ? -1 : r.battery);
	return 0;
}
SHELL_CMD_ARG_REGISTER(remote, NULL, "The Siri Remote: remote [pair [s] | forget | capfix 0-3]", cmd_remote, 1, 2);

static int cmd_stitch(const struct shell *sh, size_t argc, char **argv)
{
	static uint32_t window_ms = 2000, min_ms = 50000;

	if (argc >= 2) {
		window_ms = strtoul(argv[1], NULL, 10);
	}
	if (argc >= 3) {
		min_ms = strtoul(argv[2], NULL, 10);
	}
	if (argc >= 2) {
		siri_remote_set_stitch(window_ms, min_ms);
	}
	shell_print(sh, "stitch: after a press of %u ms or more, a press within %u ms carries on the same dictation",
		    min_ms, window_ms);
	return 0;
}
SHELL_CMD_ARG_REGISTER(stitch, NULL, "One dictation past the 60 s limit: stitch [window_ms [min_ms]]", cmd_stitch, 1, 2);

static int cmd_touch(const struct shell *sh, size_t argc, char **argv)
{
	char tuning[448];

	if (argc == 3 && touchpad_set(argv[1], (int)strtol(argv[2], NULL, 10)) != 0) {
		shell_error(sh, "no such setting, or out of range: %s %s", argv[1], argv[2]);
		return -EINVAL;
	}
	touchpad_describe(tuning, sizeof(tuning));
	shell_print(sh, "touch: %s", tuning);
	return 0;
}
SHELL_CMD_ARG_REGISTER(touch, NULL, "The touchpad's tuning: touch [NAME VALUE]", cmd_touch, 1, 2);

static int cmd_dictation(const struct shell *sh, size_t argc, char **argv)
{
	uint8_t value;

	if (argc == 3 && strcmp(argv[1], "use") == 0) {
		if (strcmp(argv[2], "ropt") == 0) {
			dictation_key = KEY_RIGHT_ALT;
		} else if (strcmp(argv[2], "f18") == 0) {
			dictation_key = KEY_F18;
		} else {
			shell_error(sh, "dictation use ropt | f18");
			return -EINVAL;
		}
		value = dictation_key;
		settings_save_one("syndactyl/key", &value, sizeof(value));
	}
	shell_print(sh, "dictation key: %s (held now: 0x%02x)", dictation_key == KEY_RIGHT_ALT ? "Right Option" : "F18",
		    keyboard_held());
	return 0;
}
SHELL_CMD_ARG_REGISTER(dictation, NULL, "The dictation key: dictation [use ropt | f18]", cmd_dictation, 1, 2);

static int cmd_status(const struct shell *sh, size_t argc, char **argv)
{
	char line[48];

	ARG_UNUSED(argc);
	ARG_UNUSED(argv);
	status_line(line, sizeof(line));
	shell_print(sh, "status: %s; USB keys %s, pocket lock %s, battery %d%%", line, hid_ready() ? "ready" : "not ready",
		    keymap_pocket_locked() ? "on" : "off", battery == 0xFF ? -1 : battery);
	return 0;
}
SHELL_CMD_REGISTER(status, NULL, "The remote, the USB keyboard and the pocket lock", cmd_status);

static int cmd_opus(const struct shell *sh, size_t argc, char **argv)
{
	size_t unused = 0;

	ARG_UNUSED(argc);
	ARG_UNUSED(argv);
	k_thread_stack_space_get(&decoder_tdata, &unused);
	shell_print(sh, "opus: %u frames, mean %u us, max %u us (budget 20000), concealed %u, errors %u, dropped %u, "
		    "stack unused %u of %d",
		    opus_stats.frames, opus_stats.frames ? (uint32_t)(opus_stats.total_us / opus_stats.frames) : 0,
		    opus_stats.max_us, opus_stats.concealed, opus_stats.errors, opus_stats.dropped, (unsigned int)unused,
		    DECODE_STACK);
	return 0;
}
SHELL_CMD_REGISTER(opus, NULL, "Opus decoding: frames, time per frame, stack", cmd_opus);

static void print_conn(struct bt_conn *conn, void *data)
{
	const struct shell *sh = data;
	struct bt_conn_info info;
	char addr[BT_ADDR_LE_STR_LEN];

	if (bt_conn_get_info(conn, &info) != 0) {
		return;
	}
	bt_addr_le_to_str(info.le.dst, addr, sizeof(addr));
	shell_print(sh, "%s %s: interval %u us, latency %u, timeout %u ms", info.role == BT_CONN_ROLE_CENTRAL ?
		    "central to" : "peripheral of", addr, info.le.interval_us, info.le.latency, info.le.timeout * 10);
}

static int cmd_conns(const struct shell *sh, size_t argc, char **argv)
{
	ARG_UNUSED(argc);
	ARG_UNUSED(argv);
	bt_conn_foreach(BT_CONN_TYPE_LE, print_conn, (void *)sh);
	return 0;
}
SHELL_CMD_REGISTER(conns, NULL, "Bluetooth connections: role, interval, latency", cmd_conns);

static int on_off(const struct shell *sh, size_t argc, char **argv, bool *flag)
{
	if (argc == 2) {
		if (strcmp(argv[1], "on") == 0) {
			*flag = true;
		} else if (strcmp(argv[1], "off") == 0) {
			*flag = false;
		} else {
			shell_error(sh, "on or off");
			return -EINVAL;
		}
	}
	return 0;
}

static void print_mic(const struct shell *sh)
{
	struct mic_in_stats m;
	struct data_out_stats d;

	mic_in_get_stats(&m);
	data_out_get_stats(&d);
	shell_print(sh, "board microphone %s, %u blocks, %u errors, peak %d; data port %u lines, %u dropped (full), %u "
		    "dropped (not open)", mic_in_running() ? "on" : "off", m.blocks, m.errors, m.peak, d.lines, d.dropped,
		    d.closed);
}

static int cmd_bench(const struct shell *sh, size_t argc, char **argv)
{
	int err = on_off(sh, argc, argv, &bench);

	shell_print(sh, "bench %s: each remote press also sends the remote's audio and the board's microphone out of the "
		    "data port", bench ? "on" : "off");
	print_mic(sh);
	return err;
}
SHELL_CMD_ARG_REGISTER(bench, NULL, "The microphone benchmark: bench [on | off]", cmd_bench, 1, 1);

static int cmd_fallback(const struct shell *sh, size_t argc, char **argv)
{
	int err = on_off(sh, argc, argv, &fallback);

	shell_print(sh, "fallback %s: with no remote press, the board's microphone feeds the USB microphone (now %s)",
		    fallback ? "on" : "off", atomic_get(&onboard_live) ? "feeding" : "idle");
	print_mic(sh);
	return err;
}
SHELL_CMD_ARG_REGISTER(fallback, NULL, "The board's microphone as the fallback: fallback [on | off]", cmd_fallback, 1, 1);

static int cmd_micgain(const struct shell *sh, size_t argc, char **argv)
{
	if (argc == 2) {
		mic_in_set_gain_db((int)strtol(argv[1], NULL, 10));
	}
	shell_print(sh, "board microphone gain %d dB (after a 100 Hz high-pass)", mic_in_gain_db());
	return 0;
}
SHELL_CMD_ARG_REGISTER(micgain, NULL, "The board's microphone gain: micgain [0-30 dB]", cmd_micgain, 1, 1);

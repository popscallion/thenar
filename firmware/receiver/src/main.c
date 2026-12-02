/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * Receiver prototype on a Seeed XIAO nRF52840 Sense: one USB device that is a microphone, a keyboard and a serial
 * console, fed over Bluetooth LE by a handheld. The first handheld is the watch test app (watch/); its clips arrive as
 * audio in the microphone and an F18 held down for each clip.
 *
 * Console commands (shell on the USB serial port): "key tap [ms]", "key down", "key up" send F18 by hand; "link" shows
 * the link and audio counters; "tail [ms]" shows or sets how long F18 stays down after a clip's audio has played.
 */

#include <stdlib.h>

#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/shell/shell.h>

#include "audio_out.h"
#include "keyboard.h"
#include "link.h"
#include "usb_device.h"

LOG_MODULE_REGISTER(main, LOG_LEVEL_INF);

static int cmd_key_tap(const struct shell *sh, size_t argc, char **argv)
{
	long ms = argc > 1 ? strtol(argv[1], NULL, 10) : 120;

	if (ms < 1 || ms > 10000) {
		shell_error(sh, "hold time must be 1 to 10000 ms");
		return -EINVAL;
	}
	if (keyboard_set(KEY_F18, true) != 0) {
		shell_error(sh, "keyboard not ready: is the board plugged into a computer?");
		return -EAGAIN;
	}
	k_msleep(ms);
	keyboard_set(KEY_F18, false);
	shell_print(sh, "F18 tapped, held %ld ms", ms);
	return 0;
}

static int cmd_key_down(const struct shell *sh, size_t argc, char **argv)
{
	ARG_UNUSED(argc);
	ARG_UNUSED(argv);

	return keyboard_set(KEY_F18, true) == 0 ? (shell_print(sh, "F18 down"), 0) : -EAGAIN;
}

static int cmd_key_up(const struct shell *sh, size_t argc, char **argv)
{
	ARG_UNUSED(argc);
	ARG_UNUSED(argv);

	return keyboard_set(KEY_F18, false) == 0 ? (shell_print(sh, "F18 up"), 0) : -EAGAIN;
}

SHELL_STATIC_SUBCMD_SET_CREATE(key_cmds,
	SHELL_CMD_ARG(tap, NULL, "Tap F18: key tap [ms] (default 120)", cmd_key_tap, 1, 1),
	SHELL_CMD(down, NULL, "Press F18 and keep it down", cmd_key_down),
	SHELL_CMD(up, NULL, "Release F18", cmd_key_up),
	SHELL_SUBCMD_SET_END);
SHELL_CMD_REGISTER(key, &key_cmds, "Send F18 by hand", NULL);

static int cmd_link(const struct shell *sh, size_t argc, char **argv)
{
	struct link_stats l;
	struct audio_out_stats a;

	ARG_UNUSED(argc);
	ARG_UNUSED(argv);
	link_get_stats(&l);
	audio_out_get_stats(&a);
	shell_print(sh, "link: %s, ATT MTU %u, packets %u, lost %u, bad %u, clips %u (last %u), test bytes %u",
		    l.connected ? "connected" : "advertising", l.att_mtu, l.packets, l.lost, l.bad_packets, l.clips,
		    l.last_clip_id, l.test_bytes);
	shell_print(sh, "audio: mic %s, buffered %u, in %u, out %u, overflow %u, short frames %u, dropped frames %u",
		    audio_out_mic_open() ? "open" : "closed", (unsigned int)audio_out_buffered(), a.samples_in,
		    a.samples_out, a.overflow_samples, a.underrun_frames, a.frames_dropped);
	shell_print(sh, "key: %s, tail %u ms", keyboard_held() ? "F18 down" : "up", link_tail_ms());
	return 0;
}
SHELL_CMD_REGISTER(link, NULL, "Show the link, audio and key counters", cmd_link);

static int cmd_tail(const struct shell *sh, size_t argc, char **argv)
{
	if (argc > 1) {
		long ms = strtol(argv[1], NULL, 10);

		if (ms < 0 || ms > 5000) {
			shell_error(sh, "tail must be 0 to 5000 ms");
			return -EINVAL;
		}
		link_set_tail_ms(ms);
	}
	shell_print(sh, "tail %u ms", link_tail_ms());
	return 0;
}
SHELL_CMD_ARG_REGISTER(tail, NULL, "Show or set the key tail: tail [ms]", cmd_tail, 1, 1);

int main(void)
{
	if (audio_out_init() != 0 || keyboard_init() != 0) {
		return 0;
	}
	if (syndactyl_usb_enable() != 0) {
		return 0;
	}
	if (link_init() != 0) {
		return 0;
	}
	LOG_INF("receiver up: USB microphone %d Hz mono, keyboard (F18), watch link", AUDIO_SAMPLE_RATE_HZ);
	return 0;
}

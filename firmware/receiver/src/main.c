/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * Receiver on a Seeed XIAO nRF52840 Sense: one USB device that is a microphone, a keyboard and mouse and a serial
 * console, fed over Bluetooth LE by the Siri Remote (remote.c): its buttons and touchpad as keys and pointer, its audio
 * in the microphone with the dictation key held for each press.
 *
 * Console commands (shell on the USB serial port): "audio" shows the microphone's counters; "boot" each start-up
 * step's result; the remote's own in remote.h.
 */

#include <zephyr/bluetooth/bluetooth.h>
#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <hal/nrf_power.h>
#include <zephyr/fatal.h>
#include <zephyr/settings/settings.h>
#include <zephyr/sys/reboot.h>
#include <zephyr/shell/shell.h>

#include "audio_out.h"
#include "keyboard.h"
#include "remote.h"
#include "usb_device.h"

LOG_MODULE_REGISTER(main, LOG_LEVEL_INF);

static int cmd_audio(const struct shell *sh, size_t argc, char **argv)
{
	struct audio_out_stats a;

	ARG_UNUSED(argc);
	ARG_UNUSED(argv);
	audio_out_get_stats(&a);
	shell_print(sh, "audio: mic %s, buffered %u, in %u, out %u, overflow %u, short frames %u, dropped frames %u",
		    audio_out_mic_open() ? "open" : "closed", (unsigned int)audio_out_buffered(), a.samples_in,
		    a.samples_out, a.overflow_samples, a.underrun_frames, a.frames_dropped);
	return 0;
}
SHELL_CMD_REGISTER(audio, NULL, "Show the USB microphone's counters", cmd_audio);

/* Each start-up step's result, for "boot": a step that fails no longer stops the others, so USB and the console come up
 * whatever else failed (2026-12-05: on the first real board, a failure before USB left nothing to read it on).
 */
static int boot_audio = -1, boot_keyboard = -1, boot_usb = -1, boot_bt = -1, boot_remote = -1;

/* A crash restarts the board at once (the remote reconnects in a moment) and leaves its reason in the retained
 * register GPREGRET2, for "boot" to report: Zephyr's default is to halt, which leaves the board listed on USB and dead
 * (2026-12-05). Reasons: 0 CPU exception, 2 stack overflow, 3 oops, 4 panic.
 */
#define FAULT_MARK 0xA0
static int boot_fault = -1;

void k_sys_fatal_error_handler(unsigned int reason, const struct arch_esf *esf)
{
	ARG_UNUSED(esf);
	nrf_power_gpregret_set(NRF_POWER, 1, FAULT_MARK | (reason & 0x0F));
	sys_reboot(SYS_REBOOT_COLD);
	CODE_UNREACHABLE;
}

static int cmd_boot(const struct shell *sh, size_t argc, char **argv)
{
	ARG_UNUSED(argc);
	ARG_UNUSED(argv);
	shell_print(sh, "boot: audio %d, keyboard %d, usb %d, bluetooth %d, remote %d (0 is ok)", boot_audio,
		    boot_keyboard, boot_usb, boot_bt, boot_remote);
	if (boot_fault >= 0) {
		shell_print(sh, "the last restart was a crash, reason %d", boot_fault);
	}
	return 0;
}
SHELL_CMD_REGISTER(boot, NULL, "Show each start-up step's result", cmd_boot);

int main(void)
{
	uint32_t mark = nrf_power_gpregret_get(NRF_POWER, 1);

	if ((mark & 0xF0) == FAULT_MARK) {
		boot_fault = mark & 0x0F;
		LOG_ERR("the last restart was a crash, reason %d", boot_fault);
	}
	nrf_power_gpregret_set(NRF_POWER, 1, 0);
	boot_audio = audio_out_init();
	boot_keyboard = keyboard_init();
	boot_usb = syndactyl_usb_enable();
	boot_bt = bt_enable(NULL);
	if (boot_bt == 0) {
		settings_load(); /* the identity address, the remote's bond and address, the dictation key */
		boot_remote = remote_init();
	}
	if (boot_audio || boot_keyboard || boot_usb || boot_bt || boot_remote) {
		LOG_ERR("start-up: audio %d, keyboard %d, usb %d, bluetooth %d, remote %d", boot_audio, boot_keyboard,
			boot_usb, boot_bt, boot_remote);
	} else {
		LOG_INF("receiver up: USB microphone %d Hz mono, keyboard and mouse, Siri Remote", AUDIO_SAMPLE_RATE_HZ);
	}
	return 0;
}

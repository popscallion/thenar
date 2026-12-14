/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * Restart into the UF2 bootloader when the computer sets the serial console to 1200 baud (the "touch" Arduino-compatible
 * boards answer; they also wait for the port to close, which here never happens while the computer's helper holds the
 * console open, so the touch failed whenever it ran). The XIAO's bootloader (Adafruit's nRF52
 * bootloader) reads the general-purpose retention register at reset; holding 0x57, it mounts as a UF2 drive instead of
 * starting the firmware. So once firmware with this file is on the board, new firmware goes on with no reset-button
 * presses (scripts/flash-uf2.sh does the touch). A firmware that crashes before USB is up cannot answer the touch: then
 * a double-tap of the reset button is the way in, as before.
 */

#include <hal/nrf_power.h>
#include <zephyr/drivers/uart.h>
#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/sys/reboot.h>

#include "uf2_bootloader.h"

LOG_MODULE_REGISTER(uf2_bootloader, LOG_LEVEL_INF);

#define TOUCH_BAUD_RATE 1200
#define UF2_RESET_MAGIC 0x57 /* the bootloader's DFU_MAGIC_UF2_RESET */

static void enter_bootloader(struct k_work *work)
{
	ARG_UNUSED(work);

	nrf_power_gpregret_set(NRF_POWER, 0, UF2_RESET_MAGIC);
	sys_reboot(SYS_REBOOT_WARM);
}

static K_WORK_DELAYABLE_DEFINE(enter_bootloader_work, enter_bootloader);

void uf2_bootloader_on_usb_msg(const struct usbd_msg *msg)
{
	uint32_t baud_rate;

	if (msg->type != USBD_MSG_CDC_ACM_LINE_CODING && msg->type != USBD_MSG_CDC_ACM_CONTROL_LINE_STATE) {
		return;
	}
	if (uart_line_ctrl_get(msg->dev, UART_LINE_CTRL_BAUD_RATE, &baud_rate) != 0) {
		return;
	}

	/* Set to 1200 baud: the touch, whether or not the port is closed (DTR). Wait a moment so the USB request that
	 * carried it completes.
	 */
	if (baud_rate == TOUCH_BAUD_RATE) {
		LOG_INF("1200-baud touch: restarting into the UF2 bootloader");
		k_work_reschedule(&enter_bootloader_work, K_MSEC(100));
	}
}

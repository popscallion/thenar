/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * A USB keyboard that sends one key at a time, down on press and up on release.
 *
 * Its report descriptor is the standard keyboard one with the key range raised from 0x65 to 0x73, so F13 to F24 can be
 * sent: Zephyr's HID_KEYBOARD_REPORT_DESC() stops at 0x65, and a host drops any usage above the range a keyboard
 * declares. Needs a "zephyr,hid-device" node with protocol-code = "keyboard" in the app's devicetree overlay.
 */

#include <errno.h>
#include <string.h>

#include <zephyr/device.h>
#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/usb/class/usbd_hid.h>
#include <zephyr/usb/usbd.h>

#include "keyboard.h"

LOG_MODULE_REGISTER(keyboard, LOG_LEVEL_INF);

#define KEY_USAGE_MAX 0x73 /* F24; keeps the logical maximum a positive 8-bit value */

static const uint8_t report_desc[] = {
	HID_USAGE_PAGE(HID_USAGE_GEN_DESKTOP),
	HID_USAGE(HID_USAGE_GEN_DESKTOP_KEYBOARD),
	HID_COLLECTION(HID_COLLECTION_APPLICATION),
		/* Modifier bits: Left Control (0xE0) to Right GUI (0xE7). */
		HID_USAGE_PAGE(HID_USAGE_GEN_DESKTOP_KEYPAD),
		HID_USAGE_MIN8(0xE0),
		HID_USAGE_MAX8(0xE7),
		HID_LOGICAL_MIN8(0),
		HID_LOGICAL_MAX8(1),
		HID_REPORT_SIZE(1),
		HID_REPORT_COUNT(8),
		HID_INPUT(0x02),
		/* Reserved byte. */
		HID_REPORT_SIZE(8),
		HID_REPORT_COUNT(1),
		HID_INPUT(0x03),
		/* LED output report: Num Lock to Kana, padded to a byte. */
		HID_REPORT_SIZE(1),
		HID_REPORT_COUNT(5),
		HID_USAGE_PAGE(HID_USAGE_GEN_LEDS),
		HID_USAGE_MIN8(1),
		HID_USAGE_MAX8(5),
		HID_OUTPUT(0x02),
		HID_REPORT_SIZE(3),
		HID_REPORT_COUNT(1),
		HID_OUTPUT(0x03),
		/* Six key slots, usages 0 to F24. */
		HID_REPORT_SIZE(8),
		HID_REPORT_COUNT(6),
		HID_LOGICAL_MIN8(0),
		HID_LOGICAL_MAX8(KEY_USAGE_MAX),
		HID_USAGE_PAGE(HID_USAGE_GEN_DESKTOP_KEYPAD),
		HID_USAGE_MIN8(0),
		HID_USAGE_MAX8(KEY_USAGE_MAX),
		HID_INPUT(0x00),
	HID_END_COLLECTION,
};

#define REPORT_SIZE   8
#define REPORT_KEY1   2

static const struct device *hid_dev = DEVICE_DT_GET_ONE(zephyr_hid_device);
UDC_STATIC_BUF_DEFINE(report, REPORT_SIZE);
static K_MUTEX_DEFINE(report_lock);
static volatile bool iface_ready;
static volatile uint8_t held;

/*
 * Submitting a report blocks until the host has collected it, so reports go out from a thread of their own, never from
 * the caller (the Bluetooth receive thread, the shell). Every change is queued, so a quick down-then-up still reaches
 * the host as two reports.
 */
#define KEYBOARD_STACK_SIZE 1024
#define KEYBOARD_PRIORITY   5
K_MSGQ_DEFINE(key_changes, sizeof(uint8_t), 16, 1);

static void on_iface_ready(const struct device *dev, const bool ready)
{
	ARG_UNUSED(dev);

	iface_ready = ready;
	LOG_INF("keyboard %s", ready ? "ready" : "not ready");
}

static int on_get_report(const struct device *dev, const uint8_t type, const uint8_t id, const uint16_t len,
			 uint8_t *const buf)
{
	ARG_UNUSED(dev);
	ARG_UNUSED(id);

	if (type != HID_REPORT_TYPE_INPUT || len < REPORT_SIZE) {
		return -ENOTSUP;
	}
	k_mutex_lock(&report_lock, K_FOREVER);
	memcpy(buf, report, REPORT_SIZE);
	k_mutex_unlock(&report_lock);
	return REPORT_SIZE;
}

/* The host's LED report (Caps Lock and so on): accepted and ignored. */
static int on_set_report(const struct device *dev, const uint8_t type, const uint8_t id, const uint16_t len,
			 const uint8_t *const buf)
{
	ARG_UNUSED(dev);
	ARG_UNUSED(id);
	ARG_UNUSED(len);
	ARG_UNUSED(buf);

	return type == HID_REPORT_TYPE_OUTPUT ? 0 : -ENOTSUP;
}

static void on_output_report(const struct device *dev, const uint16_t len, const uint8_t *const buf)
{
	ARG_UNUSED(dev);
	ARG_UNUSED(len);
	ARG_UNUSED(buf);
}

/* The host choosing the boot or report protocol. Required: the device tree declares a boot keyboard (protocol-code
 * "keyboard"), and Zephyr's HID class refuses to register one without this callback, which failed USB set-up as a whole
 * (MEASURED 2026-12-05, the first real board). The report is the boot keyboard's 8 bytes either way, so nothing changes.
 */
static void on_set_protocol(const struct device *dev, const uint8_t proto)
{
	ARG_UNUSED(dev);
	LOG_INF("keyboard protocol: %s", proto == HID_PROTOCOL_BOOT ? "boot" : "report");
}

static const struct hid_device_ops ops = {
	.iface_ready = on_iface_ready,
	.get_report = on_get_report,
	.set_report = on_set_report,
	.set_protocol = on_set_protocol,
	.output_report = on_output_report,
};

int keyboard_init(void)
{
	int err;

	if (!device_is_ready(hid_dev)) {
		LOG_ERR("HID device not ready");
		return -ENODEV;
	}
	err = hid_device_register(hid_dev, report_desc, sizeof(report_desc), &ops);
	if (err) {
		LOG_ERR("HID register failed (%d)", err);
	}
	return err;
}

int keyboard_set(uint8_t usage, bool down)
{
	uint8_t next;

	if (!iface_ready) {
		return -EAGAIN;
	}
	next = down ? usage : (held == usage ? 0 : held);
	held = next;
	if (k_msgq_put(&key_changes, &next, K_NO_WAIT) != 0) {
		LOG_WRN("key queue full");
		return -ENOMEM;
	}
	return 0;
}

static void keyboard_thread(void *a, void *b, void *c)
{
	ARG_UNUSED(a);
	ARG_UNUSED(b);
	ARG_UNUSED(c);
	uint8_t key;
	int err;

	while (true) {
		k_msgq_get(&key_changes, &key, K_FOREVER);
		k_mutex_lock(&report_lock, K_FOREVER);
		memset(report, 0, REPORT_SIZE);
		if (key >= KEY_MODIFIER_FIRST && key <= KEY_MODIFIER_LAST) {
			report[0] = BIT(key - KEY_MODIFIER_FIRST); /* a lone modifier, such as Right Option */
		} else {
			report[REPORT_KEY1] = key;
		}
		k_mutex_unlock(&report_lock);
		err = hid_device_submit_report(hid_dev, REPORT_SIZE, report);
		if (err) {
			LOG_WRN("key report failed (%d)", err);
		}
	}
}

K_THREAD_DEFINE(keyboard_tid, KEYBOARD_STACK_SIZE, keyboard_thread, NULL, NULL, NULL, KEYBOARD_PRIORITY, 0, 0);

uint8_t keyboard_held(void)
{
	return held;
}

/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * See hid_out.h.
 */

#include <errno.h>
#include <string.h>

#include <zephyr/device.h>
#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/usb/class/usbd_hid.h>
#include <zephyr/usb/usbd.h>

#include "hid_out.h"

LOG_MODULE_REGISTER(hid_out, LOG_LEVEL_INF);

#define KEYBOARD_ID   1
#define CONSUMER_ID   2
#define MOUSE_ID      3
#define FOCUS_ID      4
#define FOCUS_LEASE_MS 1500 /* a hold on the movement lapses this long after the focus app last renewed it */
#define REPORT_MAX    9    /* the keyboard report: its id and 8 bytes */
#define KEY_USAGE_MAX 0x73 /* F24; keeps the logical maximum a positive 8-bit value */
#define SEND_WAIT_MS  50   /* a report the computer has not taken by then is abandoned */

static const uint8_t report_desc[] = {
	/* Keyboard, report 1: modifier bits, fn, six key slots. */
	HID_USAGE_PAGE(HID_USAGE_GEN_DESKTOP),
	HID_USAGE(HID_USAGE_GEN_DESKTOP_KEYBOARD),
	HID_COLLECTION(HID_COLLECTION_APPLICATION),
		HID_REPORT_ID(KEYBOARD_ID),
		HID_USAGE_PAGE(HID_USAGE_GEN_DESKTOP_KEYPAD),
		HID_USAGE_MIN8(0xE0),
		HID_USAGE_MAX8(0xE7),
		HID_LOGICAL_MIN8(0),
		HID_LOGICAL_MAX8(1),
		HID_REPORT_SIZE(1),
		HID_REPORT_COUNT(8),
		HID_INPUT(0x02),
		/* fn (Globe) on Apple's top-case page, bit 0, as Apple keyboards send it; then padding. */
		HID_USAGE_PAGE(0xFF),
		HID_USAGE(0x03),
		HID_LOGICAL_MIN8(0),
		HID_LOGICAL_MAX8(1),
		HID_REPORT_SIZE(1),
		HID_REPORT_COUNT(1),
		HID_INPUT(0x02),
		HID_REPORT_COUNT(7),
		HID_INPUT(0x03),
		HID_REPORT_SIZE(8),
		HID_REPORT_COUNT(6),
		HID_LOGICAL_MIN8(0),
		HID_LOGICAL_MAX8(KEY_USAGE_MAX),
		HID_USAGE_PAGE(HID_USAGE_GEN_DESKTOP_KEYPAD),
		HID_USAGE_MIN8(0),
		HID_USAGE_MAX8(KEY_USAGE_MAX),
		HID_INPUT(0x00),
	HID_END_COLLECTION,

	/* Consumer control, report 2: one 16-bit usage, 0 to 0x3FF. */
	HID_USAGE_PAGE(0x0C),
	HID_USAGE(0x01),
	HID_COLLECTION(HID_COLLECTION_APPLICATION),
		HID_REPORT_ID(CONSUMER_ID),
		HID_LOGICAL_MIN8(0),
		0x26, 0xFF, 0x03, /* Logical Maximum (0x3FF) */
		HID_USAGE_MIN8(0),
		0x2A, 0xFF, 0x03, /* Usage Maximum (0x3FF) */
		HID_REPORT_SIZE(16),
		HID_REPORT_COUNT(1),
		HID_INPUT(0x00),
	HID_END_COLLECTION,

	/* Mouse, report 3: five buttons, relative X and Y, wheel, horizontal scroll (AC Pan). */
	HID_USAGE_PAGE(HID_USAGE_GEN_DESKTOP),
	HID_USAGE(HID_USAGE_GEN_DESKTOP_MOUSE),
	HID_COLLECTION(HID_COLLECTION_APPLICATION),
		HID_REPORT_ID(MOUSE_ID),
		HID_USAGE(HID_USAGE_GEN_DESKTOP_POINTER),
		HID_COLLECTION(HID_COLLECTION_PHYSICAL),
			HID_USAGE_PAGE(HID_USAGE_GEN_BUTTON),
			HID_USAGE_MIN8(1),
			HID_USAGE_MAX8(5),
			HID_LOGICAL_MIN8(0),
			HID_LOGICAL_MAX8(1),
			HID_REPORT_SIZE(1),
			HID_REPORT_COUNT(5),
			HID_INPUT(0x02),
			HID_REPORT_COUNT(3),
			HID_INPUT(0x03),
			HID_USAGE_PAGE(HID_USAGE_GEN_DESKTOP),
			HID_USAGE(HID_USAGE_GEN_DESKTOP_X),
			HID_USAGE(HID_USAGE_GEN_DESKTOP_Y),
			HID_USAGE(HID_USAGE_GEN_DESKTOP_WHEEL),
			HID_LOGICAL_MIN8(-127),
			HID_LOGICAL_MAX8(127),
			HID_REPORT_SIZE(8),
			HID_REPORT_COUNT(3),
			HID_INPUT(0x06),
			HID_USAGE_PAGE(0x0C),
			0x0A, 0x38, 0x02, /* Usage (AC Pan) */
			HID_REPORT_COUNT(1),
			HID_INPUT(0x06),
		HID_END_COLLECTION,
	HID_END_COLLECTION,

	/* Focus, report 4, on a vendor page so no cursor moves with it: relative X and Y in, and one byte out by which the
	 * computer's focus app holds the movement (1) or releases it (0).
	 */
	0x06, 0x00, 0xFF, /* Usage Page (vendor 0xFF00) */
	HID_USAGE(0x01),
	HID_COLLECTION(HID_COLLECTION_APPLICATION),
		HID_REPORT_ID(FOCUS_ID),
		HID_USAGE(0x02),
		HID_USAGE(0x03),
		HID_LOGICAL_MIN8(-127),
		HID_LOGICAL_MAX8(127),
		HID_REPORT_SIZE(8),
		HID_REPORT_COUNT(2),
		HID_INPUT(0x06),
		HID_USAGE(0x04),
		HID_LOGICAL_MIN8(0),
		HID_LOGICAL_MAX8(1),
		HID_REPORT_COUNT(1),
		HID_OUTPUT(0x02),
	HID_END_COLLECTION,
};

static const struct device *hid_dev = DEVICE_DT_GET(DT_NODELABEL(hid_remote));

struct out_report {
	uint8_t len;
	uint8_t data[REPORT_MAX];
};

K_MSGQ_DEFINE(out_reports, sizeof(struct out_report), 48, 4);
UDC_STATIC_BUF_DEFINE(tx_buf, REPORT_MAX);
static K_SEM_DEFINE(tx_done, 0, 1);
static atomic_t ready;

/* The keyboard report's two halves: the keymap's keys, and the dictation key held for a clip (a lone modifier such as
 * Right Option, or a key such as F18).
 */
static K_MUTEX_DEFINE(state_lock);
static uint8_t map_mods, map_key, held, mouse_buttons;

static void on_iface_ready(const struct device *dev, const bool is_ready)
{
	ARG_UNUSED(dev);
	atomic_set(&ready, is_ready);
	LOG_INF("HID %s", is_ready ? "ready" : "not ready");
	if (!is_ready) {
		k_msgq_purge(&out_reports);
	}
}

static int on_get_report(const struct device *dev, const uint8_t type, const uint8_t id, const uint16_t len,
			 uint8_t *const buf)
{
	ARG_UNUSED(dev);
	ARG_UNUSED(type);
	ARG_UNUSED(id);
	ARG_UNUSED(len);
	ARG_UNUSED(buf);
	return -ENOTSUP;
}

static atomic_val_t focus_until_ms; /* uptime until which the focus app holds the movement; 0: released */

/* The focus app's hold (an output report by Set Report, there being no OUT pipe). With report ids the id comes first. */
static int on_set_report(const struct device *dev, const uint8_t type, const uint8_t id, const uint16_t len,
			 const uint8_t *const buf)
{
	ARG_UNUSED(dev);
	if (type != HID_REPORT_TYPE_OUTPUT || id != FOCUS_ID || len < 1) {
		return -ENOTSUP;
	}
	atomic_set(&focus_until_ms, buf[len - 1] ? (atomic_val_t)(k_uptime_get() + FOCUS_LEASE_MS) : 0);
	return 0;
}

bool hid_focus_held(void)
{
	return k_uptime_get() < (int64_t)atomic_get(&focus_until_ms);
}

static void on_input_report_done(const struct device *dev, const uint8_t *const report)
{
	ARG_UNUSED(dev);
	ARG_UNUSED(report);
	k_sem_give(&tx_done);
}

static const struct hid_device_ops ops = {
	.iface_ready = on_iface_ready,
	.get_report = on_get_report,
	.set_report = on_set_report,
	.input_report_done = on_input_report_done,
};

static void sender(void *a, void *b, void *c)
{
	struct out_report r;

	ARG_UNUSED(a);
	ARG_UNUSED(b);
	ARG_UNUSED(c);
	while (true) {
		k_msgq_get(&out_reports, &r, K_FOREVER);
		if (!atomic_get(&ready)) {
			continue;
		}
		memcpy(tx_buf, r.data, r.len);
		k_sem_reset(&tx_done);
		if (hid_device_submit_report(hid_dev, r.len, tx_buf) != 0) {
			continue;
		}
		if (k_sem_take(&tx_done, K_MSEC(SEND_WAIT_MS)) != 0) {
			LOG_DBG("report not taken within %d ms", SEND_WAIT_MS);
		}
	}
}

K_THREAD_DEFINE(hid_sender, 1024, sender, NULL, NULL, NULL, 4, 0, 0);

static int queue(const uint8_t *data, uint8_t len)
{
	struct out_report r = {.len = len};

	if (!atomic_get(&ready)) {
		return -EAGAIN;
	}
	memcpy(r.data, data, len);
	return k_msgq_put(&out_reports, &r, K_NO_WAIT) == 0 ? 0 : -ENOMEM;
}

/* Call with state_lock held. */
static int send_keyboard(void)
{
	uint8_t r[REPORT_MAX] = {KEYBOARD_ID, map_mods, 0, map_key};

	if (held >= KEY_MODIFIER_FIRST && held <= KEY_MODIFIER_LAST) {
		r[1] |= BIT(held - KEY_MODIFIER_FIRST);
	} else if (held) {
		r[map_key ? 4 : 3] = held;
	}
	return queue(r, sizeof(r));
}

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
	int err;

	k_mutex_lock(&state_lock, K_FOREVER);
	if (down) {
		held = usage;
	} else if (held == usage) {
		held = 0;
	}
	err = send_keyboard();
	k_mutex_unlock(&state_lock);
	return err;
}

uint8_t keyboard_held(void)
{
	return held;
}

int hid_keys(uint8_t modifiers, uint8_t key)
{
	int err;

	k_mutex_lock(&state_lock, K_FOREVER);
	map_mods = modifiers;
	map_key = key;
	err = send_keyboard();
	k_mutex_unlock(&state_lock);
	return err;
}

int hid_mouse(uint8_t buttons)
{
	uint8_t r[6] = {MOUSE_ID, buttons};

	mouse_buttons = buttons;
	return queue(r, sizeof(r));
}

int hid_mouse_motion(int8_t dx, int8_t dy, int8_t wheel, int8_t pan)
{
	uint8_t r[6] = {MOUSE_ID, mouse_buttons, (uint8_t)dx, (uint8_t)dy, (uint8_t)wheel, (uint8_t)pan};

	return queue(r, sizeof(r));
}

int hid_focus_motion(int8_t dx, int8_t dy)
{
	uint8_t r[3] = {FOCUS_ID, (uint8_t)dx, (uint8_t)dy};

	return queue(r, sizeof(r));
}

int hid_consumer_tap(uint16_t usage)
{
	uint8_t down[3] = {CONSUMER_ID, usage & 0xFF, usage >> 8};
	uint8_t up[3] = {CONSUMER_ID, 0, 0};
	int err = queue(down, sizeof(down));

	return err ? err : queue(up, sizeof(up));
}

bool hid_ready(void)
{
	return atomic_get(&ready) != 0;
}

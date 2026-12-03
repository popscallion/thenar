/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * A Bluetooth LE keyboard (HID over GATT): one key at a time, down on press and up on release. Its report reaches F24,
 * like the USB keyboard (../../common/src/keyboard.c). Reading its report needs an encrypted link, so a computer pairs
 * with it (Just Works) the first time it connects; the bond is kept across resets.
 *
 * Adapted from Zephyr's samples/bluetooth/peripheral_hids/src/hog.c (Copyright (c) 2016 Intel Corporation,
 * Apache-2.0).
 */

#include <errno.h>
#include <string.h>

#include <zephyr/bluetooth/bluetooth.h>
#include <zephyr/bluetooth/conn.h>
#include <zephyr/bluetooth/gatt.h>
#include <zephyr/bluetooth/uuid.h>
#include <zephyr/kernel.h>
#include <zephyr/usb/class/hid.h>

#include "events.h"
#include "hog.h"

#define REPORT_ID     1
#define REPORT_SIZE   8
#define REPORT_KEY1   2
#define KEY_USAGE_MAX 0x73 /* F24; keeps the logical maximum a positive 8-bit value */

enum {
	HIDS_REMOTE_WAKE = BIT(0),
	HIDS_NORMALLY_CONNECTABLE = BIT(1),
};

struct hids_info {
	uint16_t version; /* USB HID specification version, BCD */
	uint8_t code;     /* country code */
	uint8_t flags;
} __packed;

struct hids_report {
	uint8_t id;
	uint8_t type;
} __packed;

enum {
	HIDS_INPUT = 0x01,
};

static const struct hids_info info = {
	.version = 0x0111,
	.code = 0x00,
	.flags = HIDS_NORMALLY_CONNECTABLE,
};

static const struct hids_report input_ref = {
	.id = REPORT_ID,
	.type = HIDS_INPUT,
};

static const uint8_t report_map[] = {
	HID_USAGE_PAGE(HID_USAGE_GEN_DESKTOP),
	HID_USAGE(HID_USAGE_GEN_DESKTOP_KEYBOARD),
	HID_COLLECTION(HID_COLLECTION_APPLICATION),
		HID_REPORT_ID(REPORT_ID),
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

static uint8_t report[REPORT_SIZE];
static uint8_t ctrl_point;
static volatile bool subscribed;
static volatile uint8_t held;
static K_MUTEX_DEFINE(report_lock);

static ssize_t read_info(struct bt_conn *conn, const struct bt_gatt_attr *attr, void *buf, uint16_t len,
			 uint16_t offset)
{
	return bt_gatt_attr_read(conn, attr, buf, len, offset, &info, sizeof(info));
}

static ssize_t read_report_map(struct bt_conn *conn, const struct bt_gatt_attr *attr, void *buf, uint16_t len,
			       uint16_t offset)
{
	return bt_gatt_attr_read(conn, attr, buf, len, offset, report_map, sizeof(report_map));
}

static ssize_t read_report_ref(struct bt_conn *conn, const struct bt_gatt_attr *attr, void *buf, uint16_t len,
			       uint16_t offset)
{
	return bt_gatt_attr_read(conn, attr, buf, len, offset, &input_ref, sizeof(input_ref));
}

static ssize_t read_input_report(struct bt_conn *conn, const struct bt_gatt_attr *attr, void *buf, uint16_t len,
				 uint16_t offset)
{
	uint8_t copy[REPORT_SIZE];

	k_mutex_lock(&report_lock, K_FOREVER);
	memcpy(copy, report, sizeof(copy));
	k_mutex_unlock(&report_lock);
	return bt_gatt_attr_read(conn, attr, buf, len, offset, copy, sizeof(copy));
}

static void input_ccc_changed(const struct bt_gatt_attr *attr, uint16_t value)
{
	ARG_UNUSED(attr);

	subscribed = value == BT_GATT_CCC_NOTIFY;
	event_add("keyboard notifications %s", subscribed ? "on" : "off");
}

static ssize_t write_ctrl_point(struct bt_conn *conn, const struct bt_gatt_attr *attr, const void *buf, uint16_t len,
				uint16_t offset, uint8_t flags)
{
	ARG_UNUSED(conn);
	ARG_UNUSED(attr);
	ARG_UNUSED(flags);

	if (offset + len > sizeof(ctrl_point)) {
		return BT_GATT_ERR(BT_ATT_ERR_INVALID_OFFSET);
	}
	memcpy(&ctrl_point + offset, buf, len);
	return len;
}

/* Attribute 5 is the input report's characteristic declaration; notifications go through it. */
#define INPUT_REPORT_ATTR 5

BT_GATT_SERVICE_DEFINE(hog_svc,
	BT_GATT_PRIMARY_SERVICE(BT_UUID_HIDS),
	BT_GATT_CHARACTERISTIC(BT_UUID_HIDS_INFO, BT_GATT_CHRC_READ, BT_GATT_PERM_READ, read_info, NULL, NULL),
	BT_GATT_CHARACTERISTIC(BT_UUID_HIDS_REPORT_MAP, BT_GATT_CHRC_READ, BT_GATT_PERM_READ, read_report_map, NULL,
			       NULL),
	BT_GATT_CHARACTERISTIC(BT_UUID_HIDS_REPORT, BT_GATT_CHRC_READ | BT_GATT_CHRC_NOTIFY,
			       BT_GATT_PERM_READ_ENCRYPT, read_input_report, NULL, NULL),
	BT_GATT_CCC(input_ccc_changed, BT_GATT_PERM_READ_ENCRYPT | BT_GATT_PERM_WRITE_ENCRYPT),
	BT_GATT_DESCRIPTOR(BT_UUID_HIDS_REPORT_REF, BT_GATT_PERM_READ, read_report_ref, NULL, NULL),
	BT_GATT_CHARACTERISTIC(BT_UUID_HIDS_CTRL_POINT, BT_GATT_CHRC_WRITE_WITHOUT_RESP, BT_GATT_PERM_WRITE, NULL,
			       write_ctrl_point, &ctrl_point),
);

int hog_key(uint8_t usage, bool down)
{
	uint8_t copy[REPORT_SIZE];
	int err;

	if (!subscribed) {
		return -EAGAIN;
	}
	k_mutex_lock(&report_lock, K_FOREVER);
	if (down) {
		held = usage;
	} else if (held == usage) {
		held = 0;
	}
	memset(report, 0, sizeof(report));
	if (held >= KEY_MODIFIER_FIRST && held <= KEY_MODIFIER_LAST) {
		report[0] = BIT(held - KEY_MODIFIER_FIRST); /* a lone modifier, such as Right Option */
	} else {
		report[REPORT_KEY1] = held;
	}
	memcpy(copy, report, sizeof(copy));
	k_mutex_unlock(&report_lock);
	/* NULL: to every connection subscribed to the report, which is only the computer, never the watch. */
	err = bt_gatt_notify(NULL, &hog_svc.attrs[INPUT_REPORT_ATTR], copy, sizeof(copy));
	return err;
}

bool hog_subscribed(void)
{
	return subscribed;
}

uint8_t hog_held(void)
{
	return held;
}

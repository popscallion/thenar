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
#include <zephyr/sys/byteorder.h>
#include <zephyr/usb/class/hid.h>

#include "events.h"
#include "hog.h"

#define REPORT_ID     1
#define CONSUMER_ID   2
#define MOUSE_ID      3
#define MOUSE_SIZE    5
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
static const struct hids_report consumer_ref = {
	.id = CONSUMER_ID,
	.type = HIDS_INPUT,
};
static const struct hids_report mouse_ref = {
	.id = MOUSE_ID,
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
		/* Byte 1: fn (Globe) on Apple's top-case page, bit 0, as Apple keyboards and Karabiner's virtual keyboard send
		 * it; then padding.
		 */
		HID_USAGE_PAGE(0xFF),
		HID_USAGE(0x03),
		HID_LOGICAL_MIN8(0),
		HID_LOGICAL_MAX8(1),
		HID_REPORT_SIZE(1),
		HID_REPORT_COUNT(1),
		HID_INPUT(0x02),
		HID_REPORT_COUNT(7),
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

	/* Consumer control, report 2: one 16-bit usage at a time, any of 0 to 0x3FF (volume, play/pause, voice command,
	 * the Globe key's 0x29D, AC Search...).
	 */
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

	/* Mouse, report 3: five buttons, relative X and Y, wheel, and horizontal scroll (AC Pan). */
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
	return bt_gatt_attr_read(conn, attr, buf, len, offset, attr->user_data, sizeof(struct hids_report));
}

/* The consumer and mouse reports are only sent, never kept: a read returns all zeros (nothing pressed). */
static ssize_t read_zero_report(struct bt_conn *conn, const struct bt_gatt_attr *attr, void *buf, uint16_t len,
				uint16_t offset)
{
	static const uint8_t zeros[MOUSE_SIZE];

	return bt_gatt_attr_read(conn, attr, buf, len, offset, zeros, (uintptr_t)attr->user_data);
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

/* The reports' characteristic declarations, by attribute index; notifications go through them. */
#define INPUT_REPORT_ATTR    5
#define CONSUMER_REPORT_ATTR 9
#define MOUSE_REPORT_ATTR    13

BT_GATT_SERVICE_DEFINE(hog_svc,
	BT_GATT_PRIMARY_SERVICE(BT_UUID_HIDS),
	BT_GATT_CHARACTERISTIC(BT_UUID_HIDS_INFO, BT_GATT_CHRC_READ, BT_GATT_PERM_READ, read_info, NULL, NULL),
	BT_GATT_CHARACTERISTIC(BT_UUID_HIDS_REPORT_MAP, BT_GATT_CHRC_READ, BT_GATT_PERM_READ, read_report_map, NULL,
			       NULL),
	BT_GATT_CHARACTERISTIC(BT_UUID_HIDS_REPORT, BT_GATT_CHRC_READ | BT_GATT_CHRC_NOTIFY,
			       BT_GATT_PERM_READ_ENCRYPT, read_input_report, NULL, NULL),
	BT_GATT_CCC(input_ccc_changed, BT_GATT_PERM_READ_ENCRYPT | BT_GATT_PERM_WRITE_ENCRYPT),
	BT_GATT_DESCRIPTOR(BT_UUID_HIDS_REPORT_REF, BT_GATT_PERM_READ, read_report_ref, NULL, (void *)&input_ref),
	BT_GATT_CHARACTERISTIC(BT_UUID_HIDS_REPORT, BT_GATT_CHRC_READ | BT_GATT_CHRC_NOTIFY,
			       BT_GATT_PERM_READ_ENCRYPT, read_zero_report, NULL, (void *)2),
	BT_GATT_CCC(NULL, BT_GATT_PERM_READ_ENCRYPT | BT_GATT_PERM_WRITE_ENCRYPT),
	BT_GATT_DESCRIPTOR(BT_UUID_HIDS_REPORT_REF, BT_GATT_PERM_READ, read_report_ref, NULL, (void *)&consumer_ref),
	BT_GATT_CHARACTERISTIC(BT_UUID_HIDS_REPORT, BT_GATT_CHRC_READ | BT_GATT_CHRC_NOTIFY,
			       BT_GATT_PERM_READ_ENCRYPT, read_zero_report, NULL, (void *)MOUSE_SIZE),
	BT_GATT_CCC(NULL, BT_GATT_PERM_READ_ENCRYPT | BT_GATT_PERM_WRITE_ENCRYPT),
	BT_GATT_DESCRIPTOR(BT_UUID_HIDS_REPORT_REF, BT_GATT_PERM_READ, read_report_ref, NULL, (void *)&mouse_ref),
	BT_GATT_CHARACTERISTIC(BT_UUID_HIDS_CTRL_POINT, BT_GATT_CHRC_WRITE_WITHOUT_RESP, BT_GATT_PERM_WRITE, NULL,
			       write_ctrl_point, &ctrl_point),
);

/* The centrals connected to this board's keyboard (the computer, a phone, the watch), and the one keys go to. */
#define PEERS 2

static struct bt_conn *peers[PEERS];
static bt_addr_le_t route;
static bool routed;

void hog_route(const bt_addr_le_t *addr)
{
	routed = addr != NULL;
	if (addr) {
		route = *addr;
	}
}

bool hog_routed(bt_addr_le_t *addr)
{
	if (routed && addr) {
		*addr = route;
	}
	return routed;
}

/* To the routed central only, if one is set (an error if it is not connected: never to another device instead), else
 * to every connection subscribed to the report.
 */
static int notify_routed(int attr, const void *data, uint16_t len)
{
	if (!routed) {
		return bt_gatt_notify(NULL, &hog_svc.attrs[attr], data, len);
	}
	for (int i = 0; i < PEERS; i++) {
		if (peers[i] && bt_addr_le_eq(bt_conn_get_dst(peers[i]), &route)) {
			return bt_gatt_notify(peers[i], &hog_svc.attrs[attr], data, len);
		}
	}
	return -ENOTCONN;
}

/* The keyboard report is two parts OR'd together: the keymap's (map_mods, map_key) and the dictation key (held), so
 * neither can release the other. Call with report_lock held.
 */
static uint8_t map_mods, map_key;

static void compose(uint8_t *copy)
{
	memset(report, 0, sizeof(report));
	report[0] = map_mods;
	report[REPORT_KEY1] = map_key;
	if (held >= KEY_MODIFIER_FIRST && held <= KEY_MODIFIER_LAST) {
		report[0] |= BIT(held - KEY_MODIFIER_FIRST); /* a lone modifier, such as Right Option */
	} else if (held) {
		report[map_key ? REPORT_KEY1 + 1 : REPORT_KEY1] = held;
	}
	memcpy(copy, report, REPORT_SIZE);
}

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
	compose(copy);
	k_mutex_unlock(&report_lock);
	err = notify_routed(INPUT_REPORT_ATTR, copy, sizeof(copy));
	return err;
}

int hog_keys(uint8_t modifiers, uint8_t key)
{
	uint8_t copy[REPORT_SIZE];

	if (!subscribed) {
		return -EAGAIN;
	}
	k_mutex_lock(&report_lock, K_FOREVER);
	map_mods = modifiers;
	map_key = key;
	compose(copy);
	k_mutex_unlock(&report_lock);
	return notify_routed(INPUT_REPORT_ATTR, copy, sizeof(copy));
}

/* The mouse buttons last sent: movement carries them, so a drag (the button held while the pointer moves) stays one. */
static uint8_t mouse_buttons;

int hog_mouse(uint8_t buttons)
{
	uint8_t r[MOUSE_SIZE] = {buttons};

	mouse_buttons = buttons;
	return notify_routed(MOUSE_REPORT_ATTR, r, sizeof(r));
}

int hog_mouse_motion(int8_t dx, int8_t dy, int8_t wheel, int8_t pan)
{
	uint8_t r[MOUSE_SIZE] = {mouse_buttons, (uint8_t)dx, (uint8_t)dy, (uint8_t)wheel, (uint8_t)pan};

	return notify_routed(MOUSE_REPORT_ATTR, r, sizeof(r));
}

bool hog_subscribed(void)
{
	return subscribed;
}

uint8_t hog_held(void)
{
	return held;
}

/* --- Test sends to one central. -------------------------------------------------------------------------------- */

static void peer_connected(struct bt_conn *conn, uint8_t err)
{
	struct bt_conn_info info;

	if (err || bt_conn_get_info(conn, &info) != 0 || info.role != BT_CONN_ROLE_PERIPHERAL) {
		return;
	}
	for (int i = 0; i < PEERS; i++) {
		if (peers[i] == NULL) {
			peers[i] = bt_conn_ref(conn);
			return;
		}
	}
}

static void peer_disconnected(struct bt_conn *conn, uint8_t reason)
{
	ARG_UNUSED(reason);
	for (int i = 0; i < PEERS; i++) {
		if (peers[i] == conn) {
			bt_conn_unref(peers[i]);
			peers[i] = NULL;
		}
	}
}

BT_CONN_CB_DEFINE(hog_peers) = {
	.connected = peer_connected,
	.disconnected = peer_disconnected,
};

struct bt_conn *hog_peer(int index)
{
	return index >= 0 && index < PEERS ? peers[index] : NULL;
}

bool hog_peer_subscribed(int index)
{
	struct bt_conn *conn = hog_peer(index);

	return conn != NULL && bt_gatt_is_subscribed(conn, &hog_svc.attrs[INPUT_REPORT_ATTR + 1], BT_GATT_CCC_NOTIFY);
}

static int notify_to(int index, int attr, const void *data, uint16_t len)
{
	struct bt_conn *conn = hog_peer(index);

	if (conn == NULL) {
		return -ENOTCONN;
	}
	return bt_gatt_notify(conn, &hog_svc.attrs[attr], data, len);
}

int hog_test_keyboard(int index, uint8_t modifiers, bool fn, uint8_t key)
{
	uint8_t r[REPORT_SIZE] = {modifiers, fn ? 1 : 0, key};

	return notify_to(index, INPUT_REPORT_ATTR, r, sizeof(r));
}

int hog_test_consumer(int index, uint16_t usage)
{
	uint8_t r[2];

	sys_put_le16(usage, r);
	return notify_to(index, CONSUMER_REPORT_ATTR, r, sizeof(r));
}

int hog_test_mouse(int index, uint8_t buttons, int8_t x, int8_t y, int8_t wheel, int8_t pan)
{
	uint8_t r[MOUSE_SIZE] = {buttons, (uint8_t)x, (uint8_t)y, (uint8_t)wheel, (uint8_t)pan};

	return notify_to(index, MOUSE_REPORT_ATTR, r, sizeof(r));
}

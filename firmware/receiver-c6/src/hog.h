/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 */

#ifndef SYNDACTYL_HOG_H_
#define SYNDACTYL_HOG_H_

#include <stdbool.h>
#include <stdint.h>

#include <zephyr/bluetooth/addr.h>

/* HID keyboard usages this firmware sends. F13 to F24 are 0x68 to 0x73. */
#define KEY_F18 0x6D
/* The modifiers, Left Control (0xE0) to Right GUI (0xE7), are sent as bits of the report's modifier byte. */
#define KEY_MODIFIER_FIRST 0xE0
#define KEY_MODIFIER_LAST  0xE7
#define KEY_RIGHT_ALT      0xE6 /* Right Option on a Mac */
#define KEY_RIGHT_GUI      0xE7 /* Right Command on a Mac */

/* Press (down = true) or release one key on the Bluetooth keyboard. Returns 0 on success, -EAGAIN while no computer
 * has paired and subscribed to the keyboard.
 */
int hog_key(uint8_t usage, bool down);

/* Whether a computer is subscribed to the keyboard's reports now. */
bool hog_subscribed(void);

/* The keymap's reports, to the routed central (see hog_route): one keyboard report (modifier bits and one key), one
 * mouse report (button bits). 0, -EAGAIN (not subscribed) or -ENOTCONN (the routed central is not connected).
 */
int hog_keys(uint8_t modifiers, uint8_t key);
int hog_mouse(uint8_t buttons);
/* Pointer movement and scrolling, with the buttons last sent by hog_mouse (a drag): right, down, wheel up, pan right
 * are positive.
 */
int hog_mouse_motion(int8_t dx, int8_t dy, int8_t wheel, int8_t pan);

/* Where keys go: one central by its address, or NULL for every subscribed central. hog_routed() says which. */
void hog_route(const bt_addr_le_t *addr);
bool hog_routed(bt_addr_le_t *addr);


/* Test sends to one central only, by slot (0 or 1, in connection order; see hog_peer): one report each, so a press
 * needs a second call with everything released. Each returns 0, -ENOTCONN (no central in that slot) or the notify
 * error.
 */
struct bt_conn;
struct bt_conn *hog_peer(int index);
bool hog_peer_subscribed(int index);
int hog_test_keyboard(int index, uint8_t modifiers, bool fn, uint8_t key);
int hog_test_consumer(int index, uint16_t usage);
int hog_test_mouse(int index, uint8_t buttons, int8_t x, int8_t y, int8_t wheel, int8_t pan);

/* The key held now, or 0. */
uint8_t hog_held(void);

#endif

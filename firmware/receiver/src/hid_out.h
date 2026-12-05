/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * The receiver's USB keyboard, consumer keys and mouse, as one HID device with three reports (the same reports the
 * ESP32-C6 stand-in sends over Bluetooth, receiver-c6/src/hog.c): keyboard (report 1, with the fn key on Apple's
 * top-case page), consumer (2), mouse (3: five buttons, X, Y, wheel, horizontal scroll). It also provides keyboard.h,
 * so the watch link's dictation key goes through it: the key held for a clip and the keymap's keys are sent together
 * in one keyboard report.
 *
 * Reports go out from a thread of their own, one at a time; while the computer has not configured the device, or has
 * suspended it, they are dropped (nothing is listening).
 */

#ifndef SYNDACTYL_HID_OUT_H_
#define SYNDACTYL_HID_OUT_H_

#include <stdbool.h>
#include <stdint.h>

#include "keyboard.h"

#define KEY_RIGHT_GUI 0xE7 /* Right Command */

/* The keymap's keys: modifier bits (Left Control 0x01 ... Right GUI 0x80) and one key (0 for none), sent together
 * with the dictation key if it is held.
 */
int hid_keys(uint8_t modifiers, uint8_t key);

/* Mouse buttons (bit 0 left, 1 right). Movement sent afterwards carries them, so a drag stays one. */
int hid_mouse(uint8_t buttons);

/* Pointer movement and scrolling, with the buttons last sent: right, down, wheel up, pan right are positive. */
int hid_mouse_motion(int8_t dx, int8_t dy, int8_t wheel, int8_t pan);

/* One consumer usage (0 to 0x3FF), pressed and released. */
int hid_consumer_tap(uint16_t usage);

/* Whether the computer has configured the device and not suspended it (reports are being taken). */
bool hid_ready(void);

#endif

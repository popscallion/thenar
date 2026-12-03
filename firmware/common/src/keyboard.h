/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 */

#ifndef SYNDACTYL_KEYBOARD_H_
#define SYNDACTYL_KEYBOARD_H_

#include <stdbool.h>
#include <stdint.h>

/* HID keyboard usages this firmware sends. F13 to F24 are 0x68 to 0x73. */
#define KEY_F18 0x6D
/* The modifiers, Left Control (0xE0) to Right GUI (0xE7), are sent as bits of the report's modifier byte. */
#define KEY_MODIFIER_FIRST 0xE0
#define KEY_MODIFIER_LAST  0xE7
#define KEY_RIGHT_ALT      0xE6 /* Right Option on a Mac */

/* Register the USB keyboard. Call before syndactyl_usb_enable(). Returns 0 on success. */
int keyboard_init(void);

/* Press (down = true) or release one key. One key at a time: pressing another replaces it. Returns 0 on success,
 * -EAGAIN while the host has not set the keyboard up yet.
 */
int keyboard_set(uint8_t usage, bool down);

/* The key held now, or 0. */
uint8_t keyboard_held(void);

#endif

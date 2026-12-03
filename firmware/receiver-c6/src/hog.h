/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 */

#ifndef SYNDACTYL_HOG_H_
#define SYNDACTYL_HOG_H_

#include <stdbool.h>
#include <stdint.h>

/* HID keyboard usages this firmware sends. F13 to F24 are 0x68 to 0x73. */
#define KEY_F18 0x6D

/* Press (down = true) or release one key on the Bluetooth keyboard. Returns 0 on success, -EAGAIN while no computer
 * has paired and subscribed to the keyboard.
 */
int hog_key(uint8_t usage, bool down);

/* Whether a computer is subscribed to the keyboard's reports now. */
bool hog_subscribed(void);

/* The key held now, or 0. */
uint8_t hog_held(void);

#endif

/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * The Siri Remote's touch surface as a pointer and a scroll wheel. One finger moves the pointer; with Play/Pause held
 * (the layer) the same finger scrolls, up and down and sideways; with "circle" on, a touch that lands near the edge
 * scrolls by going round it (clockwise is down). A finger hovering near the pad is not a touch. Two fingers do
 * nothing of their own: only the first finger counts. The pointer freezes while any button is down and briefly after
 * (a click presses through the glass and moves the reading), and every touch is ignored while Siri is down. Frames
 * come about every 15 ms while a finger touches, none otherwise.
 */

#ifndef SYNDACTYL_TOUCHPAD_H_
#define SYNDACTYL_TOUCHPAD_H_

#include <stdbool.h>
#include <stdint.h>

struct touchpad_output {
	/* Move the pointer (right and down are positive). */
	int (*move)(int8_t dx, int8_t dy);
	/* Scroll: wheel (up is positive) and pan (right is positive). */
	int (*scroll)(int8_t wheel, int8_t pan);
};

void touchpad_init(const struct touchpad_output *out);

/* A touch report from the remote (any thread). */
void touchpad_frame(const uint8_t *data, uint16_t len);

/* A button report from the remote (any thread): presses freeze the pointer. */
void touchpad_buttons(uint16_t buttons);

/* Tuning, by name: "gain" and "accel" (pointer, in hundredths), "step" (finger-scroll units a wheel step), "angle"
 * (edge-scroll milliradians a step), "edge" (distance from the centre where a touch scrolls round), "cx" and "cy" (the
 * pad's centre), "contact" (the touch-or-hover byte's lowest value that counts as a touch), "circle" (1 turns edge
 * scroll on),
 * "smooth" (percent of each new reading taken; 100 is none), "deadzone" (pad units the pointer must travel before it
 * moves, after a touch lands or a click), "invert" (1 reverses both scroll directions), "off" (1 turns the touchpad
 * off). Returns 0, or -EINVAL.
 */
int touchpad_set(const char *name, int value);

/* The current tuning, one line of "name value" pairs. */
void touchpad_describe(char *buf, int len);

#endif

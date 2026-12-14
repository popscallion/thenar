/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * The Siri Remote's touch surface as a pointer and a scroll wheel. One finger moves the pointer; with Play/Pause held
 * (the layer) it still does, and the computer's snapping stands aside (precision); with "circle" on, a touch that lands near the edge
 * scrolls by going round it (clockwise is down). A finger hovering near the pad is not a touch. Two fingers do
 * nothing of their own: only the first finger counts. The pointer freezes while any button is down and briefly after
 * (a click presses through the glass and moves the reading), except in a drag (the centre click held while the finger
 * travels: the left button stays down and the pointer moves), and every touch is ignored while Siri is down. Frames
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
	/* Optional (may be NULL): one line a reading while "trace" is on, saying what became of it. */
	void (*trace)(const char *line);
	/* Optional (may be NULL): a touch has ended, for a usage log: how long it lasted, the pixels the pointer was sent,
	 * the edge-scroll steps, and whether it was a drag.
	 */
	void (*touch_done)(int ms, int px, int circle, bool drag);
	/* Optional (may be NULL): a touch has started (the finger landed). */
	void (*touch_start)(void);
};

void touchpad_init(const struct touchpad_output *out);

/* A touch report from the remote (any thread). */
void touchpad_frame(const uint8_t *data, uint16_t len);

/* A button report from the remote (any thread): presses freeze the pointer. */
void touchpad_buttons(uint16_t buttons);

/* Tuning, by name. The pointer: "smooth" (in precision, the percent of each reading taken; outside it the pointer
 * gets each reading as it comes); "deadzone" (in precision, pad units the pointer must travel before it moves, after a
 * touch lands or a click); "lift" (1 freezes the pointer while the touch byte falls, the finger leaving). A touch starts
 * with the remote's own hover flag clear and the touch byte at "floor" or more, or the touch byte at "soft" or more for
 * "streak" readings in a row, flag or not; "keep" is how far the touch byte may then fall before the touch ends (the
 * flag no longer counts). Edge scrolling: "circle" (1: a touch landing beyond "edge" from the centre that goes round
 * it, judged after "rimsettle" readings: pointing once it comes "rimbail" in from "edge" or its travel toward or away
 * from the centre passes "rimratio" tenths of its travel round it, otherwise a scroll from "turn" milliradians round;
 * 0 off), "angle" (milliradians a step), "cx" and "cy" (the pad's centre), "invert" (1 reverses the direction).
 * Dragging: "drag" (pad units the finger travels with the centre click held, before it becomes its hold, for the click
 * to become a drag; 0 off). "rejoin" (ms: a shorter gap in the readings continues the touch). "off" (1 turns the
 * touchpad off). "trace" (1: a line a reading). Returns 0, or -EINVAL.
 */
int touchpad_set(const char *name, int value);

/* The current tuning, one line of "name value" pairs. */
void touchpad_describe(char *buf, int len);

#endif

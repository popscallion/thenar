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
	 * the finger-scroll steps, the edge-scroll steps, and whether it was a drag.
	 */
	void (*touch_done)(int ms, int px, int scroll, int circle, bool drag);
	/* Optional (may be NULL): a touch has started (the finger landed). */
	void (*touch_start)(void);
};

void touchpad_init(const struct touchpad_output *out);

/* A touch report from the remote (any thread). */
void touchpad_frame(const uint8_t *data, uint16_t len);

/* A button report from the remote (any thread): presses freeze the pointer. */
void touchpad_buttons(uint16_t buttons);

/* Tuning, by name. The pointer: "filter" (1 adaptive, slow moves smoothed hard and fast ones barely; 0 a fixed share
 * "smooth" percent of each reading), "fcmin" (filter 1's cut-off when still, tenths of a hertz) and "beta" (its rise
 * with speed, ten-thousandths of a hertz per pad unit a second); "curve" (1: pixels a pad unit rise smoothly from
 * "gmin" to "gmax", in hundredths, between "v0" and "v1" pad units a second; 0: "gain" + "accel" x the frame's step);
 * "lift" (1 freezes the pointer while the touch byte falls, the finger leaving); "deadzone" (pad units the pointer must
 * travel before it moves, after a touch lands or a click); "gate" (2: a touch starts with the remote's own hover flag
 * clear and the touch byte at "floor" or more, or the touch byte at "soft" or more for "streak" readings in a row, flag
 * or not; 1: flag and floor only; 0: the touch byte at "contact" or more); "keep" (how far the touch byte may then fall
 * before the touch ends; from then on, gate 2 ignores the flag). Scrolling: "step" (finger-scroll units a wheel step),
 * "circle" (edge scroll: 1 a touch landing beyond "edge" from the centre that goes round it, judged after "rimsettle"
 * readings, from "turn" milliradians, pointing if it slides inward more than "rimratio" tenths of its travel round or comes
 * "rimbail" in from "edge"; 2 any touch once it has gone "loop" milliradians round the centre; 0 off),
 * "angle" (edge-scroll milliradians a step), "cx" and "cy" (the pad's centre), "invert" (1 reverses both scroll
 * directions). Dragging: "drag" (pad units the finger travels with the centre click held, before it becomes its
 * hold, for the click to become a drag; 0 off). "off" (1 turns the touchpad off). "trace" (1: a line a reading). Returns 0, or -EINVAL.
 */
int touchpad_set(const char *name, int value);

/* The current tuning, one line of "name value" pairs. */
void touchpad_describe(char *buf, int len);

#endif

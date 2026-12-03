/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * The frame layout, as measured on remote firmware 0x0033 (the remote-route plan, its touch test): byte 0 is 0x32,
 * bytes 1-2 a counter, byte 3 flags, then 7 bytes a finger: X and Y as signed 12-bit numbers (X grows to the right, Y
 * upward), then size and pressure, then a byte that tells touch from hover (about 25 to 37 touching, 3 to 14 with the
 * finger a few millimetres away, where size and pressure stay as high as a touch). The centre rests near (-340, -400)
 * and the edge is about 390 units out. A click shows one frame of zero size and pressure: that is skipped, not taken
 * as a lift.
 */

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <zephyr/kernel.h>
#include <zephyr/sys/atomic.h>
#include <zephyr/sys/util.h>

#include "keymap.h"
#include "touchpad.h"

#define LIFT_MS       40  /* no frame for this long: the finger has lifted */
#define SETTLE_FRAMES 2   /* the first frames of a touch move while the finger lands */
#define FREEZE_MS     150 /* after a button comes up */

#define BUTTONS_FREEZE (REMOTE_CENTRE | REMOTE_UP | REMOTE_RIGHT | REMOTE_DOWN | REMOTE_LEFT)

struct frame {
	int16_t x, y;
	uint8_t size, pressure;
	int64_t at;
};

static const struct touchpad_output *out;

/* Tuning (see touchpad.h). */
static int gain = 80;
static int accel = 3;
static int step = 40;
static int angle = 350;
static int edge = 270;
static int cx = -340, cy = -400;
static bool invert;
static bool off;
static int min_contact = 18;  /* byte 9 of a finger: below this, a finger hovering near the pad, not touching */
static bool circle;           /* edge scroll: off, so the whole pad points */
static int smooth = 50;       /* percent of each new reading taken (100: none) */
static int deadzone = 4;      /* pointer travel, in pad units, that must add up before the pointer moves */

/* One touch. */
static bool touching;
static int64_t last_at;
static int16_t last_x, last_y;
static int frames;
static bool edge_touch;
static int sx, sy;             /* the smoothed position, in hundredths of a pad unit */
static int moved_x, moved_y;   /* pointer travel since the touch began or the pointer last rested */
static bool pointer_live;      /* travel has passed the dead zone */
static int rem_x, rem_y;       /* pointer movement below a pixel, in hundredths */
static int acc_wheel, acc_pan; /* finger-scroll travel not yet a step */
static int acc_angle;          /* edge-scroll turn not yet a step, in milliradians */

static atomic_t buttons;
static int64_t freeze_until;

K_MSGQ_DEFINE(touch_frames, sizeof(struct frame), 16, 4);
static void process(struct k_work *work);
static K_WORK_DEFINE(process_work, process);

static int16_t s12(int v)
{
	return (v & 0x800) ? v - 4096 : v;
}

static int8_t clamp8(int v)
{
	return CLAMP(v, -127, 127);
}

static void pointer(int dx, int dy)
{
	if (!pointer_live) {
		moved_x += dx;
		moved_y += dy;
		if (abs(moved_x) + abs(moved_y) < deadzone) {
			return;
		}
		pointer_live = true;
		dx = moved_x;
		dy = moved_y;
	}
	int speed = abs(dx) + abs(dy);
	int g = MIN(gain + accel * speed, 400);
	int mx = dx * g + rem_x;
	int my = -dy * g + rem_y; /* the pad's Y grows upward, the screen's downward */

	rem_x = mx % 100;
	rem_y = my % 100;
	mx /= 100;
	my /= 100;
	if (mx || my) {
		out->move(clamp8(mx), clamp8(my));
	}
}

static void finger_scroll(int dx, int dy)
{
	int wheel = 0, pan = 0;

	acc_wheel += dy;
	acc_pan += dx;
	while (acc_wheel >= step) {
		wheel++;
		acc_wheel -= step;
	}
	while (acc_wheel <= -step) {
		wheel--;
		acc_wheel += step;
	}
	while (acc_pan >= step) {
		pan++;
		acc_pan -= step;
	}
	while (acc_pan <= -step) {
		pan--;
		acc_pan += step;
	}
	if (wheel || pan) {
		out->scroll(clamp8(invert ? -wheel : wheel), clamp8(invert ? -pan : pan));
	}
}

static void edge_scroll(int x, int y)
{
	/* The turn between the last two readings, about the centre: sin of the angle = cross / (|a| |b|). */
	int ax = last_x - cx, ay = last_y - cy, bx = x - cx, by = y - cy;
	int64_t cross = (int64_t)ax * by - (int64_t)ay * bx;
	int64_t r2 = (int64_t)ax * ax + (int64_t)ay * ay;
	int wheel = 0;

	if (r2 < 100 * 100) {
		return; /* too near the centre to say which way it turns */
	}
	acc_angle += (int)(cross * 1000 / r2);
	while (acc_angle >= angle) {
		wheel++; /* counterclockwise (Y up): scroll up */
		acc_angle -= angle;
	}
	while (acc_angle <= -angle) {
		wheel--;
		acc_angle += angle;
	}
	if (wheel) {
		out->scroll(clamp8(invert ? -wheel : wheel), 0);
	}
}

static void handle(const struct frame *f)
{
	bool new_touch = !touching || f->at - last_at > LIFT_MS;
	int x, y, dx, dy;

	if (new_touch) {
		int ex = f->x - cx, ey = f->y - cy;

		touching = true;
		frames = 0;
		rem_x = rem_y = acc_wheel = acc_pan = acc_angle = 0;
		moved_x = moved_y = 0;
		pointer_live = false;
		edge_touch = circle && ex * ex + ey * ey > edge * edge;
		sx = f->x * 100;
		sy = f->y * 100;
		last_x = f->x;
		last_y = f->y;
		last_at = f->at;
		return;
	}
	/* Smooth: take a share of each new reading, keeping the rest of the last. */
	sx += (f->x * 100 - sx) * smooth / 100;
	sy += (f->y * 100 - sy) * smooth / 100;
	x = sx / 100;
	y = sy / 100;
	dx = x - last_x;
	dy = y - last_y;
	frames++;
	if ((atomic_get(&buttons) & REMOTE_SIRI) || keymap_pocket_locked() || off) {
		/* nothing while dictating or locked */
	} else if ((atomic_get(&buttons) & BUTTONS_FREEZE) || f->at < freeze_until || frames <= SETTLE_FRAMES) {
		/* a click pressing through the glass, or the finger landing: the dead zone applies again after */
		moved_x = moved_y = 0;
		pointer_live = false;
	} else if (keymap_layer_held()) {
		finger_scroll(dx, dy);
	} else if (edge_touch) {
		edge_scroll(x, y);
	} else {
		pointer(dx, dy);
	}
	last_x = x;
	last_y = y;
	last_at = f->at;
}

static void process(struct k_work *work)
{
	struct frame f;

	ARG_UNUSED(work);
	if (out == NULL) {
		return;
	}
	while (k_msgq_get(&touch_frames, &f, K_NO_WAIT) == 0) {
		handle(&f);
	}
}

void touchpad_init(const struct touchpad_output *output)
{
	out = output;
}

void touchpad_frame(const uint8_t *data, uint16_t len)
{
	struct frame f;

	if (len < 11 || data[0] != 0x32) {
		return;
	}
	f.x = s12(data[4] | (data[5] & 0x0F) << 8);
	f.y = s12(data[5] >> 4 | data[6] << 4);
	f.size = data[7];
	f.pressure = data[8];
	f.at = k_uptime_get();
	if (f.size == 0 && f.pressure == 0) {
		return; /* the empty frame a click shows: not a lift */
	}
	if (data[9] < min_contact) {
		return; /* a finger hovering a few millimetres away: size and pressure stay high, byte 9 drops */
	}
	if (k_msgq_put(&touch_frames, &f, K_NO_WAIT) == 0) {
		k_work_submit(&process_work);
	}
}

void touchpad_buttons(uint16_t now)
{
	uint16_t before = atomic_set(&buttons, now);

	if ((before & BUTTONS_FREEZE) && !(now & BUTTONS_FREEZE)) {
		freeze_until = k_uptime_get() + FREEZE_MS;
	}
}

int touchpad_set(const char *name, int value)
{
	static const struct {
		const char *name;
		int *value;
		int min, max;
	} knobs[] = {
		{"gain", &gain, 10, 1000}, {"accel", &accel, 0, 50}, {"step", &step, 5, 500},
		{"angle", &angle, 50, 3000}, {"edge", &edge, 0, 2000}, {"cx", &cx, -2048, 2047},
		{"cy", &cy, -2048, 2047}, {"contact", &min_contact, 0, 255},
		{"smooth", &smooth, 10, 100}, {"deadzone", &deadzone, 0, 100},
	};

	if (strcmp(name, "invert") == 0) {
		invert = value != 0;
		return 0;
	}
	if (strcmp(name, "off") == 0) {
		off = value != 0;
		return 0;
	}
	if (strcmp(name, "circle") == 0) {
		circle = value != 0;
		return 0;
	}
	for (size_t i = 0; i < ARRAY_SIZE(knobs); i++) {
		if (strcmp(name, knobs[i].name) == 0 && value >= knobs[i].min && value <= knobs[i].max) {
			*knobs[i].value = value;
			return 0;
		}
	}
	return -EINVAL;
}

void touchpad_describe(char *buf, int len)
{
	snprintf(buf, len, "gain %d accel %d step %d circle %d angle %d edge %d cx %d cy %d contact %d smooth %d "
		 "deadzone %d invert %d off %d", gain, accel, step, circle, angle, edge, cx, cy, min_contact, smooth,
		 deadzone, invert, off);
}

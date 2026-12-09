/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * The frame layout, as measured on remote firmware 0x0033 (the remote-route plan, its touch test): byte 0 is 0x32,
 * bytes 1-2 a counter (2 counts a millisecond; frames 14 to 16 ms apart), byte 3 flags, then 7 bytes a finger: X and Y
 * as signed 12-bit numbers (X grows to the right, Y upward), then size and pressure, then a byte that tells touch from
 * hover (about 25 to 37 touching, 3 to 14 with the finger a few millimetres away, where size and pressure stay as high
 * as a touch), then a byte whose bit 0x02 is the remote's own hover flag: set while the finger is near but not touching
 * (in the logs, set on 234 of 254 readings at touch byte 6 to 10 and clear on 122 of 145 at 11 to 15, where a light
 * landing begins; it stays clear through a lift-off's slide, so the lift guard is still needed). The centre rests
 * near (-340, -400) and the edge is about 390 units out. A click shows one frame of zero
 * size and pressure: that is skipped, not taken as a lift.
 *
 * Measured on L's remote (the plan's §5.4 and the tuning section): mid-touch the touch byte moves by at most 1 a frame
 * almost always, and a resting finger's position by 0 to 2 units; as the finger lifts, the touch byte falls by 3 to 13
 * a frame while the reported position slides (median 5.5 units a frame in the last kept frames, against 0 mid-touch).
 * So a falling touch byte freezes the pointer (the lift guard). Replayed on the logged touches (touch_sim and the
 * plan's tuning section): the lift guard took the motion during lift-offs from 116 px to 0, and the smooth speed curve
 * took the drift while resting from 157 px to 107; the adaptive filter (filter 1) did no better than a fixed 40 % share
 * and made swipes less even, so the fixed share is the default.
 */

#include <errno.h>
#include <stdarg.h>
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
#define FRAME_MS      15.0f

#define BUTTONS_FREEZE (REMOTE_CENTRE | REMOTE_UP | REMOTE_RIGHT | REMOTE_DOWN | REMOTE_LEFT)

struct frame {
	int16_t x, y;
	uint16_t count;
	uint8_t contact;
	int64_t at;
};

static const struct touchpad_output *out;

/* Tuning (see touchpad.h). */
static int step = 55;
static int angle = 350;
static int edge = 280;        /* circle 1: a touch landing farther out than this may be an edge scroll */
static int cx = -354, cy = -412; /* the centre of the circle L traced round the rim (touch test) */
static bool invert;
static bool off;
static int min_contact = 16;  /* byte 9 of a finger: below this, a finger hovering near the pad, not touching */
static int circle = 1;        /* edge scroll: 1 a touch landing on the rim and going round it; 2 any touch once it has
			       * gone "loop" milliradians round the centre; 0 off */
static int rim_settle = 2;    /* circle 1: readings after landing not judged (a landing slides inward) */
static int loop = 4712;       /* circle 2: the turn that makes a touch a scroll (4712: three quarters of a circle) */
static int deadzone = 10;      /* pointer travel, in pad units, that must add up before the pointer moves */
static int keep_contact = 8;  /* once touching, the touch byte may fall to this before the touch ends */
static int rejoin = 150;      /* ms: a gap in the readings shorter than this (a radio gap, or a light finger dipping out
			       * for a moment) continues the same touch, with its scroll-or-point decision kept; one
			       * touch was measured split into 33 by gaps of under 150 ms */
static int gate = 2;          /* 2: hover bit clear at "floor", or "soft" held "streak" readings; 1: bit and floor only;
			       * 0: "contact" alone */
static int soft_contact = 8;  /* gate 2: a touch byte held this high starts a touch even with the hover bit set */
static int streak_need = 3;   /* gate 2: for this many readings in a row */
static int floor_contact = 10; /* gate 1: the lowest touch byte that starts a touch */
static int filter = 0;        /* 0: a fixed share of each reading ("smooth"); 1: adaptive (1 euro) */
static int smooth = 40;       /* filter 0: percent of each new reading taken */
static int fcmin = 20;        /* filter 1: cut-off when still, tenths of a hertz */
static int beta = 100;        /* filter 1: cut-off rise with speed, ten-thousandths of a hertz per unit a second */
static int curve = 0;         /* 0: gain + accel x step (accel 0: a plain mouse, macOS accelerates); 1: a smooth rise */
static int gmin = 35, gmax = 240;  /* curve 1: pixels a pad unit, in hundredths, slow and fast */
static int v0 = 300, v1 = 4000;    /* curve 1: pad units a second where the gain starts and stops rising */
static int gain = 100, accel = 0; /* curve 0: pixels a pad unit, in hundredths; and its rise */
static int lift = 1;          /* 1: freeze while the touch byte falls (the finger lifting) */
static int turn = 220;
static int rim_ratio = 15;    /* circle 1: tenths: inward slide over round travel beyond which a rim touch is pointing */
static int rim_bail = 100;     /* circle 1: a rim touch coming this far in from "edge" is pointing */        /* edge scroll starts after this much turn round the centre, milliradians */
static bool trace;

/* One touch. */
static bool touching;
static int64_t last_at;
static uint16_t last_count;
static uint8_t last_contact;
static bool falling;
static int frames;
enum mode { POINTING, RIM_UNDECIDED, CIRCLING };
static enum mode mode;
static float rim_dx, rim_dy;   /* movement held back while a rim touch is undecided */
static float owe_dx, owe_dy;   /* held-back movement still to send, a share each reading, not in one jump */
static float bend_ax, bend_ay; /* the point the last heading was taken from */
static float bend_hx, bend_hy; /* that heading (a segment of at least BEND_SEG units), 0 until there is one */
static int rim_bend;          /* how far the heading of the movement has turned, milliradians (a circle turns its
			       * heading as far as it goes round the centre; a straight swipe near the rim does not) */
static int bend = 0;          /* percent: a circle's heading must turn at least this share of its turn round the centre, the
                                * same way (0: not required; a thumb's arc about its joint can bend the other way) */
static int rim_wait = 0;      /* ms: a rim touch still undecided this long after landing, having moved, is pointing (0: no
                                * clock: it stays undecided until its own motion decides) */
static int rim_replay = 0;    /* 1: a rim touch found to be pointing sends the movement held back meanwhile; 0: drops it
                                * (sent late, it arrived as a jump) */
#define BEND_SEG 6.0f
static float rim_tan, rim_rad; /* its travel round the centre and toward or away from it */
static int rim_angle;         /* its turn, milliradians */
static int rim_seen;          /* readings judged so far */
static int loop_angle;        /* circle 2: this touch's turn round the centre, milliradians */
static float fx, fy;           /* the filtered position */
static float vx, vy;           /* its filtered speed, units a second */
static float last_fx, last_fy; /* the filtered position last frame */
static float raw_x, raw_y;     /* the last raw reading */
static float good_x, good_y;   /* the last raw reading before the finger began to lift */
static bool flushed;           /* this touch's smoothing lag has been sent */
static float moved;            /* pointer travel since the touch began or the pointer last rested */
static bool pointer_live;      /* travel has passed the dead zone */
static float rem_x, rem_y;     /* pointer movement below a pixel */
static float acc_wheel, acc_pan; /* finger-scroll travel not yet a step */
static int acc_angle;          /* edge-scroll turn not yet a step, in milliradians */

static atomic_t buttons;
static int64_t freeze_until;

/* A drag: the finger travels "drag" pad units (Manhattan) from where it was when the centre click went down, before the
 * click becomes its hold (Return); the keymap then holds the left button and the pointer moves until the click comes up.
 * 0 turns drag off. A click pressing through the glass moves the reading 10 to 25 units (MEASURED 2026-12-03, one click).
 */
static int drag = 50;
static bool press_based, drag_asked;
static int16_t press_x, press_y;

/* This touch, for the usage log (touch_done). */
static int64_t touch_t0;
static int touch_px, touch_scroll, touch_circle;
static bool touch_drag;

K_MSGQ_DEFINE(touch_frames, sizeof(struct frame), 16, 4);
static void touch_end(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(end_work, touch_end);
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

static void tracef(const char *fmt, ...) __printf_like(1, 2);

static void tracef(const char *fmt, ...)
{
	char line[64];
	va_list args;

	if (!trace || out == NULL || out->trace == NULL) {
		return;
	}
	va_start(args, fmt);
	vsnprintf(line, sizeof(line), fmt, args);
	va_end(args);
	out->trace(line);
}

static float absf(float v)
{
	return v < 0 ? -v : v;
}

/* Speed from its two components without a square root: max + min / 2 (within about 12 %). */
static float speed2(float a, float b)
{
	a = absf(a);
	b = absf(b);
	return a > b ? a + b / 2 : b + a / 2;
}

/* The share of a new reading a low-pass filter with this cut-off takes, at this frame interval. */
static float alpha(float cutoff_hz, float dt_s)
{
	float tau = 1.0f / (6.2831853f * cutoff_hz);

	return 1.0f / (1.0f + tau / dt_s);
}

static float gain_at(float speed)
{
	if (curve == 0) {
		/* The first curve: gain + accel x (the frame's step in units). */
		return MIN(gain + accel * speed * FRAME_MS / 1000.0f, 400.0f) / 100.0f;
	}
	float t = (speed - v0) / (float)MAX(v1 - v0, 1);

	t = CLAMP(t, 0.0f, 1.0f);
	t = t * t * (3 - 2 * t); /* smoothstep */
	return (gmin + (gmax - gmin) * t) / 100.0f;
}

static void touch_report(void)
{
	if (out && out->touch_done) {
		out->touch_done((int)(last_at - touch_t0), touch_px, touch_scroll, touch_circle, touch_drag);
	}
}

static void watch_drag(const struct frame *f)
{
	if (!press_based) {
		press_x = f->x;
		press_y = f->y;
		press_based = true;
		return;
	}
	if (!drag_asked && abs(f->x - press_x) + abs(f->y - press_y) >= drag) {
		drag_asked = true;
		tracef("drag: asked");
		keymap_drag_request();
	}
}

static void pointer(float dx, float dy, float speed)
{
	if (!pointer_live) {
		moved += absf(dx) + absf(dy);
		if (moved < deadzone) {
			tracef("dead %d", (int)(moved * 10));
			return;
		}
		pointer_live = true;
	}
	float g = gain_at(speed);
	float mx = dx * g + rem_x;
	float my = -dy * g + rem_y; /* the pad's Y grows upward, the screen's downward */
	int ix = (int)mx, iy = (int)my;

	rem_x = mx - ix;
	rem_y = my - iy;
	tracef("move %d %d g%d", ix, iy, (int)(g * 100));
	if (ix || iy) {
		out->move(clamp8(ix), clamp8(iy));
		touch_px += abs(ix) + abs(iy);
	}
}

/* A touch that landed on the rim (the outer band, from "edge" out): hold its movement back until its own motion decides.
 * Pointing as soon as it comes in from the rim ("rimbail") or its travel toward or away from the centre passes "rimratio"
 * tenths of its travel round it; an edge scroll once it has turned "turn" milliradians with at least as much travel round
 * as toward or away. No clock and no heading test by default (2026-12-09: both rejected real scrolls; "rimwait" and
 * "bend" bring them back), and what was held back is dropped when the touch turns out to be pointing ("rimreplay").
 */
static void rim_decide(float dx, float dy, float x, float y)
{
	float ex = x - cx, ey = y - cy;
	float r = speed2(ex, ey);
	float along = (dx * ex + dy * ey) / (r > 1 ? r : 1);   /* toward or away from the centre */
	float around = (ex * dy - ey * dx) / (r > 1 ? r : 1);  /* round it */

	rim_dx += dx;
	rim_dy += dy;
	if (++rim_seen <= rim_settle) {
		tracef("rim settle");
		return; /* the landing's own slide, mostly inward, is not a judgement */
	}
	rim_tan += absf(around);
	rim_rad += absf(along);
	rim_angle += (int)(around * 1000 / (r > 1 ? r : 1));
	/* The heading's turn, from segments of BEND_SEG units (shorter ones are mostly noise): the angle between two
	 * successive segments, small enough that cross / (|a| |b|) stands for it.
	 */
	float sx = x - bend_ax, sy = y - bend_ay, sl = speed2(sx, sy);

	if (sl >= BEND_SEG) {
		float hl = speed2(bend_hx, bend_hy);

		if (hl > 0) {
			float c = (bend_hx * sy - bend_hy * sx) / (hl * sl);

			rim_bend += (int)(CLAMP(c, -1.0f, 1.0f) * 1000);
		}
		bend_hx = sx;
		bend_hy = sy;
		bend_ax = x;
		bend_ay = y;
	}
	bool turning = bend == 0 || ((long)rim_bend * rim_angle > 0 && abs(rim_bend) * 100 >= bend * abs(rim_angle));
	bool waited = rim_wait > 0 && k_uptime_get() - touch_t0 > rim_wait && rim_tan + rim_rad > 8;

	if (r < edge - rim_bail || (rim_rad * 10 > rim_ratio * rim_tan && rim_tan + rim_rad > 15) ||
	    (waited && !(abs(rim_angle) >= turn && turning))) {
		mode = POINTING;
		tracef("rim: pointer%s", waited ? " (waited)" : "");
		if (rim_replay) {
			owe_dx = rim_dx; /* sent over the next readings (see release_owed), so it reads as the move it was */
			owe_dy = rim_dy;
		}
	} else if (abs(rim_angle) >= turn && rim_tan >= rim_rad && turning) {
		mode = CIRCLING;
		tracef("rim: circle (bend %d)", rim_bend);
	} else {
		tracef("rim ? t%d r%d a%d b%d", (int)rim_tan, (int)rim_rad, rim_angle, rim_bend);
	}
}

static __unused void finger_scroll(float dx, float dy) /* the layer used to scroll; kept for a later gesture */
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
		tracef("scroll %d %d", wheel, pan);
		if (!keymap_tab_switching()) {
			out->scroll(clamp8(invert ? -wheel : wheel), clamp8(invert ? -pan : pan));
		}
		touch_scroll += abs(wheel) + abs(pan);
	}
}

static void edge_scroll(int lx, int ly, int x, int y)
{
	/* The turn between the last two readings, about the centre: sin of the angle = cross / (|a| |b|). */
	int ax = lx - cx, ay = ly - cy, bx = x - cx, by = y - cy;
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
		tracef("circle %d", wheel);
		if (!keymap_tab_switching()) {
			out->scroll(clamp8(invert ? -wheel : wheel), 0);
		}
		touch_circle += abs(wheel);
	}
}

/* The smoothing trails the finger; when a touch ends, the part of the move it has not yet passed on would be lost (most
 * of a tiny move: measured, an 8-unit move sent 1 px). Send it, up to the last reading before the finger began to
 * lift, so the lift's own slide stays out. Pointer touches only, once a touch.
 */
static void flush_lag(void)
{
	/* Locked (Siri held, the pocket lock, the touchpad off): nothing the finger did may reach the pointer, at a lift
	 * either. Drop what the smoothing held, so it is not sent later in one jump.
	 */
	if ((atomic_get(&buttons) & REMOTE_SIRI) || keymap_pocket_locked() || off) {
		flushed = true;
		last_fx = fx = good_x;
		last_fy = fy = good_y;
		return;
	}
	if (flushed || mode != POINTING || frames <= SETTLE_FRAMES) {
		flushed = true;
		return;
	}
	flushed = true;
	float dx = good_x - last_fx, dy = good_y - last_fy;

	if (absf(dx) + absf(dy) >= 0.5f) {
		tracef("flush %d %d", (int)dx, (int)dy);
		pointer(dx, dy, 0);
	}
	last_fx = fx = good_x;
	last_fy = fy = good_y;
}

/* Held-back movement from an undecided rim touch: a quarter of what is left (at least 2 units) each reading. */
static void release_owed(float *dx, float *dy)
{
	float ax = absf(owe_dx), ay = absf(owe_dy);

	if (ax + ay < 0.5f) {
		owe_dx = owe_dy = 0;
		return;
	}
	float share = MAX(0.25f, 2.0f / MAX(ax + ay, 2.0f));

	share = MIN(share, 1.0f);
	*dx += owe_dx * share;
	*dy += owe_dy * share;
	owe_dx -= owe_dx * share;
	owe_dy -= owe_dy * share;
}

static void handle(const struct frame *f)
{
	bool new_touch = !touching;
	float dt, dx, dy, speed;

	if (touching && f->at - last_at > LIFT_MS) {
		/* A gap shorter than `rejoin` (the touch has not ended): the same touch. Its decision, settle frames and
		 * dead zone stay; only the position is taken afresh, so the gap's travel does not arrive as one jump.
		 */
		tracef("rejoin after %d ms", (int)(f->at - last_at));
		fx = last_fx = raw_x = good_x = f->x;
		fy = last_fy = raw_y = good_y = f->y;
		vx = vy = 0;
		falling = false;
		flushed = false;
		last_count = f->count;
		last_contact = f->contact;
		last_at = f->at;
		k_work_reschedule(&end_work, K_MSEC(rejoin + 5));
		return;
	}
	if (new_touch) {
		int ex = f->x - cx, ey = f->y - cy;

		touching = true;
		touch_t0 = f->at;
		if (out && out->touch_start) {
			out->touch_start();
		}
		touch_px = touch_scroll = touch_circle = 0;
		touch_drag = false;
		frames = 0;
		falling = false;
		flushed = false;
		acc_wheel = acc_pan = 0; /* the pointer's sub-pixel remainder carries over: tiny moves add up */
		acc_angle = 0;
		moved = 0;
		pointer_live = false;
		mode = circle == 1 && ex * ex + ey * ey > edge * edge ? RIM_UNDECIDED : POINTING;
		rim_dx = rim_dy = rim_tan = rim_rad = 0;
		owe_dx = owe_dy = 0;
		bend_ax = f->x;
		bend_ay = f->y;
		bend_hx = bend_hy = 0;
		rim_bend = 0;
		rim_angle = rim_seen = loop_angle = 0;
		tracef("land c%u x%d y%d%s", f->contact, f->x, f->y, mode == RIM_UNDECIDED ? " rim" : "");
		fx = last_fx = raw_x = good_x = f->x;
		fy = last_fy = raw_y = good_y = f->y;
		vx = vy = 0;
		last_count = f->count;
		last_contact = f->contact;
		last_at = f->at;
		return;
	}
	/* The remote's own clock: arrival times bunch now and then (two frames in one radio event). */
	dt = ((uint16_t)(f->count - last_count)) / 2000.0f;
	if (dt < 0.004f || dt > 0.06f) {
		dt = FRAME_MS / 1000.0f;
	}
	if (filter == 1) {
		vx += alpha(1.0f, dt) * ((f->x - raw_x) / dt - vx);
		vy += alpha(1.0f, dt) * ((f->y - raw_y) / dt - vy);
		float a = alpha(fcmin / 10.0f + beta / 10000.0f * speed2(vx, vy), dt);

		fx += a * (f->x - fx);
		fy += a * (f->y - fy);
	} else {
		fx += (f->x - fx) * smooth / 100.0f;
		fy += (f->y - fy) * smooth / 100.0f;
		vx = (fx - last_fx) / dt;
		vy = (fy - last_fy) / dt;
	}
	dx = fx - last_fx;
	dy = fy - last_fy;
	speed = speed2(vx, vy);
	/* The lift guard: a touch byte falling by 3 or more, and still falling, is the finger leaving. */
	bool was_falling = falling;

	falling = lift && (f->contact + 2 < last_contact || (falling && f->contact < last_contact));
	if (!falling) {
		good_x = f->x;
		good_y = f->y;
	} else if (!was_falling) {
		flush_lag(); /* send the move the finger made before it began to lift, which the smoothing still held */
	}
	frames++;
	if (trace) {
		tracef("c%u x%d y%d", f->contact, f->x, f->y);
	}
	uint16_t held_buttons = atomic_get(&buttons);

	if (!(held_buttons & REMOTE_CENTRE)) {
		press_based = false;
		drag_asked = false;
	}
	if ((held_buttons & REMOTE_SIRI) || keymap_pocket_locked() || off) {
		tracef("locked");
	} else if (keymap_dragging() && !falling) {
		pointer_live = true; /* the drag's travel has passed its own threshold */
		touch_drag = true;
		pointer(dx, dy, speed);
	} else if ((held_buttons & BUTTONS_FREEZE) || f->at < freeze_until || frames <= SETTLE_FRAMES) {
		/* a click pressing through the glass, or the finger landing: the dead zone applies again after */
		if (drag && (held_buttons & BUTTONS_FREEZE) == REMOTE_CENTRE && frames > SETTLE_FRAMES &&
		    !keymap_layer_held()) {
			watch_drag(f);
		}
		tracef(frames <= SETTLE_FRAMES ? "settle" : "button");
		moved = 0;
		pointer_live = false;
	} else if (falling) {
		tracef("lifting"); /* the finger lifting: its reading slides */
	} else if (keymap_layer_held()) {
		pointer(dx, dy, speed); /* precision: the layer held, the pointer moves freely (snapping stands aside) */
	} else if (mode == RIM_UNDECIDED) {
		rim_decide(dx, dy, fx, fy);
	} else if (mode == CIRCLING) {
		edge_scroll((int)last_fx, (int)last_fy, (int)fx, (int)fy);
	} else {
		release_owed(&dx, &dy);
		pointer(dx, dy, speed);
		if (circle == 2) {
			/* Any touch that keeps going round the centre becomes a scroll: pointing almost never loops that far. */
			float ex = fx - cx, ey = fy - cy;
			float r = speed2(ex, ey);

			if (r > 100) {
				loop_angle += (int)((ex * dy - ey * dx) * 1000 / (r * r));
			}
			if (abs(loop_angle) >= loop) {
				mode = CIRCLING;
				tracef("loop: circle");
			}
		}
	}
	last_fx = fx;
	last_fy = fy;
	raw_x = f->x;
	raw_y = f->y;
	last_count = f->count;
	last_contact = f->contact;
	last_at = f->at;
	k_work_reschedule(&end_work, K_MSEC(rejoin + 5));
}

/* No reading for LIFT_MS: the touch has ended; send what the smoothing still held, at once rather than at the next
 * touch.
 */
static void touch_end(struct k_work *work)
{
	ARG_UNUSED(work);
	if (touching && k_uptime_get() - last_at >= rejoin) {
		flush_lag();
		touching = false;
		touch_report();
	}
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
	if (data[7] == 0 && data[8] == 0) {
		return; /* the empty frame a click shows: not a lift */
	}
	/* A touch starts at min_contact (below it, a finger hovering a few millimetres away: size and pressure stay high,
	 * byte 9 drops) and then lasts until the byte falls below keep_contact, so a light touch dipping under the hover
	 * level mid-move is not taken as a lift and a fresh landing (which costs the settle frames and the dead zone).
	 */
	static bool tracking;
	static int64_t last_seen;
	static int streak;
	int64_t now = k_uptime_get();

	if (now - last_seen > rejoin) {
		tracking = false; /* no reading at all for `rejoin`: the finger has gone (a shorter gap keeps the touch's
				   * looser keep_contact threshold, so a light finger is not lost to a radio gap) */
		streak = 0;
	}
	last_seen = now;
	bool hover_bit = (data[10] & 0x02) != 0;
	bool touch;

	if (tracking) {
		/* Once touching, the touch byte alone decides: the remote's hover flag stays set on a light moving finger
		 * (measured: half a second of a steady move at touch byte 8 to 11 with the flag set, all dropped).
		 */
		touch = data[9] >= keep_contact && (gate == 2 || !(gate == 1 && hover_bit));
	} else if (gate == 2) {
		streak = data[9] >= soft_contact ? streak + 1 : 0;
		touch = (!hover_bit && data[9] >= floor_contact) || streak >= streak_need;
	} else if (gate == 1) {
		touch = !hover_bit && data[9] >= floor_contact;
	} else {
		touch = data[9] >= min_contact;
	}
	if (!touch) {
		if (trace && out && out->trace) {
			char line[32];

			snprintf(line, sizeof(line), "hover c%u%s", data[9], hover_bit ? " h" : "");
			out->trace(line);
		}
		tracking = false;
		return;
	}
	tracking = true;
	streak = 0;
	f.x = s12(data[4] | (data[5] & 0x0F) << 8);
	f.y = s12(data[5] >> 4 | data[6] << 4);
	f.count = data[1] | data[2] << 8;
	f.contact = data[9];
	f.at = now;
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
		{"step", &step, 5, 500}, {"angle", &angle, 50, 3000}, {"edge", &edge, 0, 2000},
		{"cx", &cx, -2048, 2047}, {"cy", &cy, -2048, 2047}, {"contact", &min_contact, 0, 255},
		{"deadzone", &deadzone, 0, 100}, {"filter", &filter, 0, 1}, {"smooth", &smooth, 10, 100},
		{"fcmin", &fcmin, 1, 300}, {"beta", &beta, 0, 2000}, {"curve", &curve, 0, 1},
		{"gmin", &gmin, 5, 1000}, {"gmax", &gmax, 5, 2000}, {"v0", &v0, 0, 10000}, {"v1", &v1, 1, 20000},
		{"gain", &gain, 10, 1000}, {"accel", &accel, 0, 50}, {"lift", &lift, 0, 1},
		{"keep", &keep_contact, 0, 255}, {"turn", &turn, 0, 6283}, {"gate", &gate, 0, 2},
		{"soft", &soft_contact, 0, 255}, {"streak", &streak_need, 1, 20}, {"circle", &circle, 0, 2},
		{"rimsettle", &rim_settle, 0, 20}, {"rimratio", &rim_ratio, 5, 100}, {"rimbail", &rim_bail, 0, 400}, {"loop", &loop, 500, 12566}, {"drag", &drag, 0, 500}, {"rejoin", &rejoin, 41, 1000}, {"bend", &bend, 0, 150}, {"rimwait", &rim_wait, 0, 5000}, {"rimreplay", &rim_replay, 0, 1},
		{"floor", &floor_contact, 0, 255},
	};

	if (strcmp(name, "invert") == 0) {
		invert = value != 0;
		return 0;
	}
	if (strcmp(name, "off") == 0) {
		off = value != 0;
		return 0;
	}
	if (strcmp(name, "trace") == 0) {
		trace = value != 0;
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
	snprintf(buf, len, "filter %d fcmin %d beta %d smooth %d curve %d gmin %d gmax %d v0 %d v1 %d gain %d accel %d "
		 "lift %d deadzone %d gate %d floor %d soft %d streak %d contact %d keep %d step %d circle %d edge %d "
		 "rimsettle %d rimratio %d rimbail %d turn %d loop %d angle %d cx %d cy %d invert %d drag %d rejoin %d bend %d rimwait %d rimreplay %d off %d trace %d", filter, fcmin, beta,
		 smooth, curve, gmin, gmax, v0, v1, gain, accel, lift, deadzone, gate, floor_contact, soft_contact,
		 streak_need, min_contact, keep_contact, step, circle, edge, rim_settle, rim_ratio, rim_bail, turn, loop, angle, cx, cy, invert,
		 drag, rejoin, bend, rim_wait, rim_replay, off, trace);
}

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
 * plan's tuning section): the lift guard took the motion during lift-offs from 116 px to 0; an adaptive filter did no
 * better than a fixed 40 % share and made swipes less even, so the fixed share is the one kept. It and the dead zone
 * apply only in precision (Play/Pause held): otherwise the computer's snapping steadies the pointer, and the pointer
 * gets each reading as it comes.
 */

#include <errno.h>
#include <math.h>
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

#define BUTTONS_FREEZE (REMOTE_CENTRE | REMOTE_UP | REMOTE_RIGHT | REMOTE_DOWN | REMOTE_LEFT)

struct frame {
	int16_t x, y;
	uint8_t contact;
	int64_t at;
};

static const struct touchpad_output *out;

/* Tuning (see touchpad.h and the knob table at touchpad_set). */
static int angle = 350;
static int edge = 280;        /* a touch landing farther out than this may be an edge scroll */
static int cx = -354, cy = -412; /* the centre of the circle L traced round the rim (touch test) */
static int invert;
static int off;
static int circle = 1;        /* edge scroll: 1 a touch landing on the rim and going round it; 0 off */
static int rim_settle = 2;    /* readings after landing not judged (a landing slides inward) */
static int deadzone = 10;     /* precision: pointer travel, in pad units, that must add up before the pointer moves */
static int keep_contact = 8;  /* once touching, the touch byte may fall to this before the touch ends */
static int rejoin = 150;      /* ms: a gap in the readings shorter than this (a radio gap, or a light finger dipping out
			       * for a moment) continues the same touch, with its scroll-or-point decision kept; one
			       * touch was measured split into 33 by gaps of under 150 ms */
static int soft_contact = 8;  /* a touch byte held this high starts a touch even with the hover bit set */
static int streak_need = 3;   /* for this many readings in a row */
static int floor_contact = 10; /* the lowest touch byte that starts a touch with the hover bit clear */
static int smooth = 40;       /* precision: percent of each new reading taken */
static int lift = 1;          /* 1: freeze while the touch byte falls (the finger lifting) */
static int turn = 220;        /* edge scroll starts after this much turn round the centre, milliradians */
static int rim_ratio = 15;    /* tenths: travel toward or away from the centre over travel round it beyond which a rim
			       * touch is pointing */
static int rim_bail = 100;    /* a rim touch coming this far in from "edge" is pointing */
static int bend = 5;          /* percent: at "turn", an edge scroll only if the movement's own heading has turned at least
			       * this share of its turn round the centre, either way (a thumb's arc about its joint can
			       * bend the other way); a straight stroke near the rim, which runs round the centre without
			       * turning, is pointing (0: not required) */
#define BEND_SEG 6.0f         /* units: the heading is taken over segments at least this long (shorter ones are noise) */
static int trace;

/* One touch. */
static bool touching;
static int64_t last_at;
static uint8_t last_contact;
static bool falling;
static int frames;
enum mode { POINTING, RIM_UNDECIDED, CIRCLING };
static enum mode mode;
static float rim_tan, rim_rad; /* its travel round the centre and toward or away from it */
static int rim_angle;         /* its turn, milliradians */
static int rim_seen;          /* readings judged so far */
static int rim_bend;          /* how far the movement's heading has turned, milliradians */
static float bend_ax, bend_ay; /* where the last heading segment began */
static float bend_hx, bend_hy; /* that heading, 0 until there is one */
static float fx, fy;           /* the smoothed position (edge scrolling, and the pointer in precision) */
static float last_fx, last_fy; /* the smoothed position last frame */
static float raw_x, raw_y;     /* the last raw reading */
static float good_x, good_y;   /* the last raw reading before the finger began to lift */
static bool flushed;           /* this touch's smoothing lag has been sent */
static float moved;            /* pointer travel since the touch began or the pointer last rested */
static bool pointer_live;      /* travel has passed the dead zone */
static float rem_x, rem_y;     /* pointer movement below a pixel */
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
static int touch_px, touch_circle;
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

/* How far a point is from the pad's centre: the one measure for the landing test and the bail. */
static float radius(float x, float y)
{
	return sqrtf((x - cx) * (x - cx) + (y - cy) * (y - cy));
}

static void touch_report(void)
{
	if (out && out->touch_done) {
		out->touch_done((int)(last_at - touch_t0), touch_px, touch_circle, touch_drag);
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

static void pointer(float dx, float dy)
{
	if (!pointer_live) {
		if (keymap_layer_held()) { /* the dead zone is precision's: snapping steadies the pointer otherwise */
			moved += absf(dx) + absf(dy);
			if (moved < deadzone) {
				tracef("dead %d", (int)(moved * 10));
				return;
			}
		}
		pointer_live = true;
	}
	float mx = dx + rem_x;
	float my = -dy + rem_y; /* the pad's Y grows upward, the screen's downward */
	int ix = (int)mx, iy = (int)my;

	rem_x = mx - ix;
	rem_y = my - iy;
	tracef("move %d %d", ix, iy);
	if (ix || iy) {
		out->move(clamp8(ix), clamp8(iy));
		touch_px += abs(ix) + abs(iy);
	}
}

/* A touch that landed on the rim (the outer band, from "edge" out): hold its movement back until its own motion decides,
 * after "rimsettle" readings. Pointing as soon as it comes "rimbail" in from the rim, or its travel toward or away from
 * the centre passes "rimratio" tenths of its travel round it; otherwise, once it has turned "turn" milliradians round the
 * centre, an edge scroll if it curved ("bend"), pointing if it went straight (a sideways stroke near the top or bottom
 * runs round the centre without curving). No touch is left undecided between two thresholds. What was held back is
 * dropped when the touch turns out to be pointing (sent late, it arrived as a jump).
 */
static void rim_decide(float dx, float dy, float x, float y)
{
	float ex = x - cx, ey = y - cy;
	float r = radius(x, y);
	float along = (dx * ex + dy * ey) / (r > 1 ? r : 1);   /* toward or away from the centre */
	float around = (ex * dy - ey * dx) / (r > 1 ? r : 1);  /* round it */

	if (++rim_seen <= rim_settle) {
		bend_ax = x; /* the heading is measured from where judging starts */
		bend_ay = y;
		tracef("rim settle");
		return; /* the landing's own slide, mostly inward, is not a judgement */
	}
	rim_tan += absf(around);
	rim_rad += absf(along);
	rim_angle += (int)(around * 1000 / (r > 1 ? r : 1));
	/* The heading's turn: the angle between successive segments, small enough that cross / (|a| |b|) stands for it. */
	float sx = x - bend_ax, sy = y - bend_ay, sl = sqrtf(sx * sx + sy * sy);

	if (sl >= BEND_SEG) {
		float hl = sqrtf(bend_hx * bend_hx + bend_hy * bend_hy);

		if (hl > 0) {
			rim_bend += (int)(CLAMP((bend_hx * sy - bend_hy * sx) / (hl * sl), -1.0f, 1.0f) * 1000);
		}
		bend_hx = sx;
		bend_hy = sy;
		bend_ax = x;
		bend_ay = y;
	}
	if (r < edge - rim_bail || (rim_rad * 10 > rim_ratio * rim_tan && rim_tan + rim_rad > 15)) {
		mode = POINTING;
		tracef("rim: pointer");
	} else if (abs(rim_angle) >= turn && abs(rim_bend) * 100 >= bend * abs(rim_angle)) {
		mode = CIRCLING;
		tracef("rim: circle (bend %d)", rim_bend);
	} else if (abs(rim_angle) >= turn) {
		mode = POINTING;
		tracef("rim: pointer (straight, bend %d)", rim_bend);
	} else {
		tracef("rim ? t%d r%d a%d b%d", (int)rim_tan, (int)rim_rad, rim_angle, rim_bend);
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

/* In precision the smoothing trails the finger; when a touch ends, the part of the move it has not yet passed on would
 * be lost (most of a tiny move: measured, an 8-unit move sent 1 px). Send it, up to the last reading before the finger
 * began to lift, so the lift's own slide stays out. Pointer touches only, once a touch. Outside precision the pointer
 * had each reading as it came: nothing is owed.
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
	if (flushed || mode != POINTING || frames <= SETTLE_FRAMES || !keymap_layer_held()) {
		flushed = true;
		return;
	}
	flushed = true;
	float dx = good_x - last_fx, dy = good_y - last_fy;

	if (absf(dx) + absf(dy) >= 0.5f) {
		tracef("flush %d %d", (int)dx, (int)dy);
		pointer(dx, dy);
	}
	last_fx = fx = good_x;
	last_fy = fy = good_y;
}

static void handle(const struct frame *f)
{
	bool new_touch = !touching;
	float dx, dy;

	if (touching && f->at - last_at > LIFT_MS) {
		/* A gap shorter than `rejoin` (the touch has not ended): the same touch. Its decision, settle frames and
		 * dead zone stay; only the position is taken afresh, so the gap's travel does not arrive as one jump.
		 */
		tracef("rejoin after %d ms", (int)(f->at - last_at));
		fx = last_fx = raw_x = good_x = f->x;
		fy = last_fy = raw_y = good_y = f->y;
		falling = false;
		flushed = false;
		last_contact = f->contact;
		last_at = f->at;
		k_work_reschedule(&end_work, K_MSEC(rejoin + 5));
		return;
	}
	if (new_touch) {
		touching = true;
		touch_t0 = f->at;
		if (out && out->touch_start) {
			out->touch_start();
		}
		touch_px = touch_circle = 0;
		touch_drag = false;
		frames = 0;
		falling = false;
		flushed = false;
		acc_angle = 0; /* the pointer's sub-pixel remainder carries over: tiny moves add up */
		moved = 0;
		pointer_live = false;
		mode = circle && radius(f->x, f->y) > edge ? RIM_UNDECIDED : POINTING;
		rim_tan = rim_rad = 0;
		rim_angle = rim_seen = rim_bend = 0;
		bend_hx = bend_hy = 0;
		tracef("land c%u x%d y%d%s", f->contact, f->x, f->y, mode == RIM_UNDECIDED ? " rim" : "");
		fx = last_fx = raw_x = good_x = f->x;
		fy = last_fy = raw_y = good_y = f->y;
		last_contact = f->contact;
		last_at = f->at;
		return;
	}
	fx += (f->x - fx) * smooth / 100.0f;
	fy += (f->y - fy) * smooth / 100.0f;
	/* The pointer's step: smoothed in precision, the reading as it came otherwise. */
	bool precise = keymap_layer_held();

	dx = precise ? fx - last_fx : f->x - raw_x;
	dy = precise ? fy - last_fy : f->y - raw_y;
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
		pointer(dx, dy);
	} else if ((held_buttons & BUTTONS_FREEZE) || f->at < freeze_until || frames <= SETTLE_FRAMES) {
		/* a click pressing through the glass, or the finger landing: the dead zone applies again after */
		if (drag && (held_buttons & BUTTONS_FREEZE) == REMOTE_CENTRE && frames > SETTLE_FRAMES && !precise) {
			watch_drag(f);
		}
		tracef(frames <= SETTLE_FRAMES ? "settle" : "button");
		moved = 0;
		pointer_live = false;
	} else if (falling) {
		tracef("lifting"); /* the finger lifting: its reading slides */
	} else if (precise) {
		pointer(dx, dy); /* precision: the layer held, the pointer moves freely (snapping stands aside) */
	} else if (mode == RIM_UNDECIDED) {
		rim_decide(fx - last_fx, fy - last_fy, fx, fy);
	} else if (mode == CIRCLING) {
		edge_scroll((int)last_fx, (int)last_fy, (int)fx, (int)fy);
	} else {
		pointer(dx, dy);
	}
	last_fx = fx;
	last_fy = fy;
	raw_x = f->x;
	raw_y = f->y;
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
	/* A touch starts with the remote's hover flag clear and the touch byte at "floor", or the touch byte at "soft" for
	 * "streak" readings in a row, flag or not (below that, a finger hovering a few millimetres away: size and pressure
	 * stay high, byte 9 drops); it then lasts until the byte falls below keep_contact, so a light touch dipping under
	 * the hover level mid-move is not taken as a lift and a fresh landing (which costs the settle frames).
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
		touch = data[9] >= keep_contact;
	} else {
		streak = data[9] >= soft_contact ? streak + 1 : 0;
		touch = (!hover_bit && data[9] >= floor_contact) || streak >= streak_need;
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

/* Every setting, in the order "touch" lists them; "trace" stays last (the computer's helper reads the line's end). */
static const struct {
	const char *name;
	int *value;
	int min, max;
} knobs[] = {
	{"smooth", &smooth, 10, 100}, {"deadzone", &deadzone, 0, 100}, {"lift", &lift, 0, 1},
	{"floor", &floor_contact, 0, 255}, {"soft", &soft_contact, 0, 255}, {"streak", &streak_need, 1, 20},
	{"keep", &keep_contact, 0, 255}, {"circle", &circle, 0, 1}, {"edge", &edge, 0, 2000},
	{"rimsettle", &rim_settle, 0, 20}, {"rimratio", &rim_ratio, 5, 100}, {"rimbail", &rim_bail, 0, 400}, {"bend", &bend, 0, 100},
	{"turn", &turn, 0, 6283}, {"angle", &angle, 50, 3000}, {"cx", &cx, -2048, 2047}, {"cy", &cy, -2048, 2047},
	{"invert", &invert, 0, 1}, {"drag", &drag, 0, 500}, {"rejoin", &rejoin, 41, 1000}, {"off", &off, 0, 1},
	{"trace", &trace, 0, 1},
};

int touchpad_set(const char *name, int value)
{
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
	int n = 0;

	buf[0] = '\0';
	for (size_t i = 0; i < ARRAY_SIZE(knobs) && n < len; i++) {
		n += snprintf(buf + n, len - n, "%s%s %d", i ? " " : "", knobs[i].name, *knobs[i].value);
	}
}

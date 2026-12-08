/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 */

#include <stdarg.h>
#include <stdio.h>
#include <string.h>

#include <zephyr/kernel.h>
#include <zephyr/sys/atomic.h>
#include <zephyr/sys/util.h>

#include "keymap.h"

/* Modifier bits and keyboard usages. */
#define M_CTRL  0x01
#define M_SHIFT 0x02
#define M_ALT   0x04
#define M_GUI   0x08

#define U_C      0x06
#define U_F      0x09
#define U_H      0x0B
#define U_Q      0x14
#define U_V      0x19
#define U_W      0x1A
#define U_RETURN 0x28
#define U_ESC    0x29
#define U_BKSP   0x2A
#define U_TAB    0x2B
#define U_SPACE  0x2C
#define U_DEL    0x4C
#define U_RIGHT  0x4F
#define U_LEFT   0x50
#define U_DOWN   0x51
#define U_UP     0x52

/* Timing. */
#define HOLD_MS       400   /* a tap-or-hold button becomes a hold */
#define PLAY_TAP_MS   300   /* Play/Pause released sooner, with nothing else pressed, is Return */
#define REPEAT_CAP_MS 10000 /* a held button stops repeating */
#define SWITCHER_CAP  10000 /* a switcher lets go of its modifier */
#define POCKET_MS     (30 * 60 * 1000)
#define TICK_MS       10
#define DRAG_CAP_MS   30000 /* a drag lets go of the button */

#define CENTRE 3 /* REMOTE_CENTRE's bit */
#define POWER  4 /* REMOTE_POWER's bit */

/* The buttons' names in the usage log, by bit. */
static const char *const names[] = {"tv", "vol+", "vol-", "centre", "power", "siri", "back", "mute", "play",
				    "up", "right", "down", "left"};

#define BUTTONS 13

enum kind { K_NONE, K_TAP_HOLD, K_REPEAT, K_SWITCHER, K_HELD_TAB };
enum act { A_NONE, A_KEY, A_CLICK, A_POCKET, A_STATUS };

struct action {
	uint8_t type;
	uint8_t mods;
	uint8_t key; /* the button bits for A_CLICK */
};

struct state_map {
	uint8_t kind;
	struct action tap;     /* K_TAP_HOLD: on a quick release; K_REPEAT, K_SWITCHER: at once, then repeated */
	struct action hold;    /* K_TAP_HOLD: once the button has been held HOLD_MS */
	uint16_t delay_ms;     /* K_REPEAT, K_SWITCHER: first repeat */
	uint16_t interval_ms;  /* K_REPEAT, K_SWITCHER: then every */
	struct action fast;    /* K_REPEAT: what repeats once the button has been held fast_after_ms (Back: words) */
	uint16_t fast_after_ms;
	uint16_t fast_interval_ms;
};

#define KEY(m, k)  {A_KEY, (m), (k)}
#define CLICK(b)   {A_CLICK, 0, (b)}
#define POCKET     {A_POCKET, 0, 0}
#define STATUS     {A_STATUS, 0, 0}
#define NONE_ACT   {A_NONE, 0, 0}

#define TAP_HOLD(t, h)       {K_TAP_HOLD, t, h, 0, 0, NONE_ACT, 0, 0}
#define REPEAT(t, d, i)      {K_REPEAT, t, NONE_ACT, d, i, NONE_ACT, 0, 0}
#define REPEAT_FAST(t, f)    {K_REPEAT, t, NONE_ACT, 400, 60, f, 1000, 150}
#define SWITCHER(t)          {K_SWITCHER, t, NONE_ACT, 500, 300, NONE_ACT, 0, 0}
#define HELD_TAB(t)          {K_HELD_TAB, t, NONE_ACT, 500, 400, NONE_ACT, 0, 0}
#define NOTHING              {K_NONE, NONE_ACT, NONE_ACT, 0, 0, NONE_ACT, 0, 0}

/* The Mac's map (the remote-route plan's reconciled table), by button bit; [0] without the layer, [1] with it. */
static const struct state_map map[BUTTONS][2] = {
	/* TV: Mission Control, Raycast or Spotlight; App Exposé, the status line. */
	[0] = {TAP_HOLD(KEY(M_CTRL, U_UP), KEY(M_GUI, U_SPACE)), TAP_HOLD(KEY(M_CTRL, U_DOWN), STATUS)},
	/* Volume up: previous tab, Control held between presses (an app's recent-first tab list); the app switcher, next. */
	[1] = {HELD_TAB(KEY(M_CTRL | M_SHIFT, U_TAB)), SWITCHER(KEY(M_GUI, U_TAB))},
	/* Volume down: next tab, the same; the app switcher, previous. */
	[2] = {HELD_TAB(KEY(M_CTRL, U_TAB)), SWITCHER(KEY(M_GUI | M_SHIFT, U_TAB))},
	/* Centre: click, Return; right click, Return. */
	[3] = {TAP_HOLD(CLICK(1), KEY(0, U_RETURN)), TAP_HOLD(CLICK(2), KEY(0, U_RETURN))},
	/* Power: Escape, lock screen; close tab or window, the pocket lock. */
	[4] = {TAP_HOLD(KEY(0, U_ESC), KEY(M_CTRL | M_GUI, U_Q)), TAP_HOLD(KEY(M_GUI, U_W), POCKET)},
	/* Siri: the dictation key, elsewhere. */
	[5] = {NOTHING, NOTHING},
	/* Back: Backspace, faster then by words; Forward Delete, the same. */
	[6] = {REPEAT_FAST(KEY(0, U_BKSP), KEY(M_ALT, U_BKSP)), REPEAT_FAST(KEY(0, U_DEL), KEY(M_ALT, U_DEL))},
	/* Mute: Homerow's click mode (Control+Option+Command+H), its search mode (Control+Option+Command+F); Copy,
	 * Raycast's clipboard history. Homerow's shortcuts as set on the Mac it runs on. */
	[7] = {TAP_HOLD(KEY(M_CTRL | M_ALT | M_GUI, U_H), KEY(M_CTRL | M_ALT | M_GUI, U_F)),
	       TAP_HOLD(KEY(M_GUI, U_C), KEY(M_GUI | M_SHIFT, U_V))},
	/* Play/Pause: Return or the layer, handled apart. */
	[8] = {NOTHING, NOTHING},
	/* The ring: arrows; on the layer, text selection (Option+Shift+arrow: by word, by paragraph). */
	[9] = {REPEAT(KEY(0, U_UP), 400, 60), REPEAT(KEY(M_ALT | M_SHIFT, U_UP), 400, 150)},
	[10] = {REPEAT(KEY(0, U_RIGHT), 400, 60), REPEAT(KEY(M_ALT | M_SHIFT, U_RIGHT), 400, 150)},
	[11] = {REPEAT(KEY(0, U_DOWN), 400, 60), REPEAT(KEY(M_ALT | M_SHIFT, U_DOWN), 400, 150)},
	[12] = {REPEAT(KEY(0, U_LEFT), 400, 60), REPEAT(KEY(M_ALT | M_SHIFT, U_LEFT), 400, 150)},
};

struct bstate {
	bool down;
	bool layer;
	bool held_fired;
	bool fast_used; /* a repeat reached its faster action (Back: by words): logged once */
	int64_t at;
	int64_t next;
};

struct event {
	uint16_t buttons;
	int64_t at;
};

static const struct keymap_output *out;
static struct bstate bs[BUTTONS];
static uint16_t prev;
static atomic_t raw;
static bool play_down, play_used;
static int64_t play_at;
/* A switcher holds one modifier between presses: Command for the app switcher (while the layer is held), Control for
 * tab switching (until a pick: a Play/Pause or centre press picks and does nothing else, Power cancels with Escape, a
 * touch on the touchpad or any other button picks; so an app with a recent-first list shows it for as long as needed).
 */
static uint8_t held;
static int64_t held_at;
static bool pocket;
static atomic_t reset_pending;
/* A drag: the centre click held while the finger moves (asked by the touchpad, keymap_drag_request). */
static atomic_t drag_pending, dragging;
/* A touch landed on the touchpad (keymap_touch): tab switching picks. */
static atomic_t touch_pending;
static int64_t drag_at;

K_MSGQ_DEFINE(keymap_events, sizeof(struct event), 32, 4);
static void process(struct k_work *work);
static K_WORK_DEFINE(process_work, process);
static void tick(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(tick_work, tick);
static void pocket_timeout(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(pocket_work, pocket_timeout);

static void note(const char *fmt, ...) __printf_like(1, 2);

static void note(const char *fmt, ...)
{
	char text[64];
	va_list args;

	if (out == NULL || out->note == NULL) {
		return;
	}
	va_start(args, fmt);
	vsnprintf(text, sizeof(text), fmt, args);
	va_end(args);
	out->note(text);
}

/* A whole key press: the modifiers first, then the key, then both up, so every app sees the chord in order. */
static void tap_keys(uint8_t mods, uint8_t key)
{
	if (mods) {
		out->keys(mods, 0);
	}
	out->keys(mods, key);
	if (mods) {
		out->keys(mods, 0);
	}
	out->keys(0, 0);
}

static bool is_switch(int i, bool layer)
{
	uint8_t kind = map[i][layer ? 1 : 0].kind;

	return kind == K_SWITCHER || kind == K_HELD_TAB;
}

static void end_switcher(void)
{
	if (!held) {
		return;
	}
	note("switcher: modifier 0x%02x up", held);
	held = 0;
	out->keys(0, 0);
	/* A button still held must not go on repeating as a whole Cmd+Tab or Ctrl+Tab. */
	for (int i = 0; i < BUTTONS; i++) {
		if (bs[i].down && is_switch(i, bs[i].layer)) {
			bs[i].down = false;
		}
	}
}

static void set_pocket(bool on)
{
	if (pocket == on) {
		return;
	}
	pocket = on;
	if (on) {
		k_work_reschedule(&pocket_work, K_MSEC(POCKET_MS));
	} else {
		k_work_cancel_delayable(&pocket_work);
	}
	note("pocket lock %s", on ? "on" : "off");
	if (out && out->pocket_changed) {
		out->pocket_changed(on);
	}
}

static void fire(const struct action *a, const char *why)
{
	switch (a->type) {
	case A_KEY:
		if (held) {
			/* Within a switcher its modifier stays down: Tab or Shift+Tab, then back to the modifier alone. */
			out->keys(a->mods, a->key);
			out->keys(held, 0);
		} else {
			tap_keys(a->mods, a->key);
		}
		if (why) {
			note("%s: key 0x%02x mods 0x%02x", why, a->key, a->mods);
		}
		break;
	case A_CLICK:
		out->mouse(a->key);
		out->mouse(0);
		note("%s: click %u", why, a->key);
		break;
	case A_POCKET:
		set_pocket(!pocket);
		break;
	case A_STATUS:
		if (out->status) {
			out->status();
		}
		break;
	default:
		break;
	}
}

/* One action for the usage log. */
static void used(int i, bool layer, const char *gesture)
{
	char what[24];

	if (out == NULL || out->use == NULL) {
		return;
	}
	snprintf(what, sizeof(what), "%s%s.%s", layer ? "L+" : "", names[i], gesture);
	out->use(what);
}

static void end_drag(const char *why)
{
	if (atomic_clear(&dragging)) {
		out->mouse(0);
		note("drag: button up (%s)", why);
	}
}

/* The centre click becomes a drag: only a press on the base layer that has not yet become its hold (Return). */
static void start_drag(void)
{
	struct bstate *b = &bs[CENTRE];

	if (!b->down || b->layer || b->held_fired || pocket || held || atomic_get(&dragging)) {
		return;
	}
	b->down = false; /* neither its tap (click) nor its hold (Return) */
	out->mouse(1);
	drag_at = k_uptime_get();
	atomic_set(&dragging, 1);
	note("drag: button down");
	used(CENTRE, false, "drag");
}

/* Let go of everything; buttons still held count again only once released. */
static void release_all(void)
{
	end_switcher();
	atomic_clear(&dragging);
	out->keys(0, 0);
	out->mouse(0);
	for (int i = 0; i < BUTTONS; i++) {
		bs[i].down = false;
	}
	if (play_down) {
		play_used = true; /* its release must not be a Return */
	}
}

static void press(int i, int64_t t)
{
	uint16_t bit = BIT(i);
	bool layer = play_down;
	const struct state_map *m = &map[i][layer ? 1 : 0];

	if (held == M_GUI && m->kind != K_SWITCHER) {
		return; /* Command is down: only walking through apps */
	}
	if (held == M_CTRL && m->kind != K_HELD_TAB && !layer) {
		if (i == CENTRE || i == POWER) {
			if (i == POWER) {
				out->keys(M_CTRL, U_ESC); /* cancel: Escape while Control is still down */
				out->keys(M_CTRL, 0);
				note("switcher: cancelled");
			} else {
				note("switcher: picked (centre)");
			}
			end_switcher();
			used(i, false, "switcher");
			return; /* neither its tap nor its hold: the press only picks or cancels */
		}
		end_switcher(); /* any other button lets go of Control first: never Ctrl+arrow (it switches desktops) */
	}
	if (play_down) {
		play_used = true;
	}
	if (pocket && !((bit == REMOTE_POWER || bit == REMOTE_TV) && layer)) {
		return; /* only the chord that ends the lock, and the status line (to see why nothing answers) */
	}
	if (m->kind == K_NONE) {
		return;
	}
	bs[i] = (struct bstate){.down = true, .layer = layer, .at = t, .next = t + m->delay_ms};
	if (m->kind == K_REPEAT) {
		fire(&m->tap, "press");
		used(i, layer, "press");
	} else if (m->kind == K_SWITCHER || m->kind == K_HELD_TAB) {
		uint8_t mod = m->kind == K_SWITCHER ? M_GUI : M_CTRL;

		if (held != mod) {
			end_switcher();
			for (int j = 0; j < BUTTONS; j++) {
				if (j != i) {
					bs[j].down = false; /* nothing else fires with the modifier down */
				}
			}
			out->keys(mod, 0);
			held = mod;
			held_at = t;
			note("switcher: modifier 0x%02x down", mod);
		}
		fire(&m->tap, "switch");
		used(i, layer, "press");
	}
}

static void release(int i)
{
	const struct state_map *m;

	if (!bs[i].down) {
		return;
	}
	bs[i].down = false;
	m = &map[i][bs[i].layer ? 1 : 0];
	if (m->kind == K_TAP_HOLD && !bs[i].held_fired && !pocket) {
		fire(&m->tap, "tap");
		used(i, bs[i].layer, "tap");
	}
}

static void play_change(bool down, int64_t t)
{
	if (down) {
		play_down = true;
		play_at = t;
		/* Pressed while something else is held: a chord, never a Return. */
		play_used = (prev & ~REMOTE_PLAY) != 0;
		if (held == M_CTRL) {
			end_switcher(); /* tab switching picks */
			play_used = true; /* its release is not a Return in the tab just picked */
			note("switcher: picked (Play/Pause)");
		}
		return;
	}
	play_down = false;
	if (held == M_GUI) {
		end_switcher(); /* the layer let go: the app switcher picks */
	}
	if (!play_used && !pocket && t - play_at < PLAY_TAP_MS) {
		tap_keys(0, U_RETURN);
		note("tap Play/Pause: Return");
		used(8, false, "tap");
	}
}

static void handle(uint16_t now, int64_t t)
{
	uint16_t changed = now ^ prev;
	uint16_t before = prev;
	bool ignore = false;

	prev = now;
	if ((changed & REMOTE_CENTRE) && !(now & REMOTE_CENTRE)) {
		end_drag("released");
	}
	if (now & REMOTE_SIRI) {
		/* Siri down: let go of everything at its press, and ignore the rest while it is held. */
		if (!(before & REMOTE_SIRI)) {
			release_all();
		}
		ignore = true;
	} else if (out->dictation_down && out->dictation_down()) {
		ignore = true; /* the dictation key's tail: still a modifier */
	}
	if (ignore) {
		if (play_down) {
			play_used = true;
		}
		if ((changed & REMOTE_PLAY) && !(now & REMOTE_PLAY)) {
			play_down = false;
			if (held == M_GUI) {
				end_switcher();
			}
		}
		return;
	}
	for (int i = 0; i < BUTTONS; i++) {
		uint16_t bit = BIT(i);

		if (!(changed & bit) || bit == REMOTE_SIRI) {
			continue;
		}
		if (bit == REMOTE_PLAY) {
			play_change((now & bit) != 0, t);
		} else if (now & bit) {
			press(i, t);
		} else {
			release(i);
		}
	}
}

static void tick(struct k_work *work)
{
	int64_t t = k_uptime_get();
	bool active = false;

	ARG_UNUSED(work);
	for (int i = 0; i < BUTTONS; i++) {
		struct bstate *b = &bs[i];
		const struct state_map *m;

		if (!b->down) {
			continue;
		}
		active = true;
		m = &map[i][b->layer ? 1 : 0];
		if (m->kind == K_TAP_HOLD) {
			if (!b->held_fired && t - b->at >= HOLD_MS) {
				b->held_fired = true;
				fire(&m->hold, "hold");
				used(i, b->layer, "hold");
			}
		} else if (t - b->at < REPEAT_CAP_MS && t >= b->next) {
			if (m->fast.type != A_NONE && t - b->at >= m->fast_after_ms) {
				fire(&m->fast, NULL);
				if (!b->fast_used) {
					b->fast_used = true;
					used(i, b->layer, "words");
				}
				b->next = t + m->fast_interval_ms;
			} else {
				fire(&m->tap, NULL);
				b->next = t + m->interval_ms;
			}
		}
	}
	if (held && t - held_at >= SWITCHER_CAP) {
		end_switcher();
	}
	if (atomic_get(&dragging) && t - drag_at >= DRAG_CAP_MS) {
		end_drag("30 s");
	}
	if (active || held || atomic_get(&dragging)) {
		k_work_reschedule(&tick_work, K_MSEC(TICK_MS));
	}
}

static void process(struct k_work *work)
{
	struct event e;

	ARG_UNUSED(work);
	if (out == NULL) {
		return;
	}
	if (atomic_clear(&reset_pending)) {
		release_all();
	}
	while (k_msgq_get(&keymap_events, &e, K_NO_WAIT) == 0) {
		handle(e.buttons, e.at);
	}
	if (atomic_clear(&touch_pending) && held == M_CTRL) {
		note("switcher: picked (touch)");
		end_switcher();
	}
	if (atomic_clear(&drag_pending)) {
		start_drag(); /* after the reports queued before it: a release already in the queue wins */
	}
	k_work_reschedule(&tick_work, K_MSEC(TICK_MS));
}

static void pocket_timeout(struct k_work *work)
{
	ARG_UNUSED(work);
	set_pocket(false);
}

void keymap_init(const struct keymap_output *output)
{
	out = output;
}

void keymap_buttons(uint16_t buttons)
{
	struct event e = {.buttons = buttons, .at = k_uptime_get()};

	atomic_set(&raw, buttons);
	if (k_msgq_put(&keymap_events, &e, K_NO_WAIT) != 0) {
		atomic_set(&reset_pending, 1); /* lost a report: let go of everything rather than guess */
	}
	k_work_submit(&process_work);
}

void keymap_reset(void)
{
	atomic_set(&reset_pending, 1);
	k_work_submit(&process_work);
}

void keymap_touch(void)
{
	atomic_set(&touch_pending, 1);
	k_work_submit(&process_work);
}

void keymap_drag_request(void)
{
	atomic_set(&drag_pending, 1);
	k_work_submit(&process_work);
}

bool keymap_dragging(void)
{
	return atomic_get(&dragging) != 0;
}

bool keymap_layer_held(void)
{
	return (atomic_get(&raw) & REMOTE_PLAY) != 0;
}

bool keymap_pocket_locked(void)
{
	return pocket;
}

void keymap_restore_pocket(bool on)
{
	pocket = on;
	if (on) {
		k_work_reschedule(&pocket_work, K_MSEC(POCKET_MS));
	}
}

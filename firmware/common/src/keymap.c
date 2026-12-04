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
#define U_D      0x07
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
#define SWITCHER_CAP  10000 /* the app switcher lets go of Command */
#define POCKET_MS     (30 * 60 * 1000)
#define TICK_MS       10

#define BUTTONS 13

enum kind { K_NONE, K_TAP_HOLD, K_REPEAT, K_SWITCHER };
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
#define NOTHING              {K_NONE, NONE_ACT, NONE_ACT, 0, 0, NONE_ACT, 0, 0}

/* The Mac's map (the remote-route plan's reconciled table), by button bit; [0] without the layer, [1] with it. */
static const struct state_map map[BUTTONS][2] = {
	/* TV: Mission Control, Raycast or Spotlight; App Exposé, the status line. */
	[0] = {TAP_HOLD(KEY(M_CTRL, U_UP), KEY(M_GUI, U_SPACE)), TAP_HOLD(KEY(M_CTRL, U_DOWN), STATUS)},
	/* Volume up: next tab; the app switcher, next. */
	[1] = {REPEAT(KEY(M_CTRL, U_TAB), 500, 400), SWITCHER(KEY(M_GUI, U_TAB))},
	/* Volume down: previous tab; the app switcher, previous. */
	[2] = {REPEAT(KEY(M_CTRL | M_SHIFT, U_TAB), 500, 400), SWITCHER(KEY(M_GUI | M_SHIFT, U_TAB))},
	/* Centre: click, Return; right click, Return. */
	[3] = {TAP_HOLD(CLICK(1), KEY(0, U_RETURN)), TAP_HOLD(CLICK(2), KEY(0, U_RETURN))},
	/* Power: Escape, lock screen; close tab or window, the pocket lock. */
	[4] = {TAP_HOLD(KEY(0, U_ESC), KEY(M_CTRL | M_GUI, U_Q)), TAP_HOLD(KEY(M_GUI, U_W), POCKET)},
	/* Siri: the dictation key, elsewhere. */
	[5] = {NOTHING, NOTHING},
	/* Back: Backspace, faster then by words; Forward Delete, the same. */
	[6] = {REPEAT_FAST(KEY(0, U_BKSP), KEY(M_ALT, U_BKSP)), REPEAT_FAST(KEY(0, U_DEL), KEY(M_ALT, U_DEL))},
	/* Mute: Paste, Raycast's dictation history; Copy, Raycast's clipboard history. */
	[7] = {TAP_HOLD(KEY(M_GUI, U_V), KEY(M_CTRL | M_SHIFT | M_ALT | M_GUI, U_D)),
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
static bool switcher;
static int64_t switcher_at;
static bool pocket;
static atomic_t reset_pending;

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

static void end_switcher(void)
{
	if (!switcher) {
		return;
	}
	switcher = false;
	out->keys(0, 0);
	/* A ring button still held must not go on repeating as a whole Cmd+Tab. */
	for (int i = 0; i < BUTTONS; i++) {
		if (bs[i].down && map[i][bs[i].layer ? 1 : 0].kind == K_SWITCHER) {
			bs[i].down = false;
		}
	}
	note("app switcher: Command up");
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
		if (switcher) {
			/* Within the app switcher Command stays down: Tab or Shift+Tab, then back to Command alone. */
			out->keys(a->mods, a->key);
			out->keys(M_GUI, 0);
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

/* Let go of everything; buttons still held count again only once released. */
static void release_all(void)
{
	end_switcher();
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
	const struct state_map *m;

	if (switcher && map[i][1].kind != K_SWITCHER) {
		return; /* Command is down: only walking through apps */
	}
	if (play_down) {
		play_used = true;
	}
	if (pocket && !((bit == REMOTE_POWER || bit == REMOTE_TV) && layer)) {
		return; /* only the chord that ends the lock, and the status line (to see why nothing answers) */
	}
	m = &map[i][layer ? 1 : 0];
	if (m->kind == K_NONE) {
		return;
	}
	bs[i] = (struct bstate){.down = true, .layer = layer, .at = t, .next = t + m->delay_ms};
	if (m->kind == K_REPEAT) {
		fire(&m->tap, "press");
	} else if (m->kind == K_SWITCHER) {
		if (!switcher) {
			for (int j = 0; j < BUTTONS; j++) {
				if (j != i) {
					bs[j].down = false; /* nothing else fires with Command down */
				}
			}
			out->keys(M_GUI, 0);
			switcher = true;
			switcher_at = t;
			note("app switcher: Command down");
		}
		fire(&m->tap, "switch");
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
	}
}

static void play_change(bool down, int64_t t)
{
	if (down) {
		play_down = true;
		play_at = t;
		/* Pressed while something else is held: a chord, never a Return. */
		play_used = (prev & ~REMOTE_PLAY) != 0;
		return;
	}
	play_down = false;
	end_switcher();
	if (!play_used && !pocket && t - play_at < PLAY_TAP_MS) {
		tap_keys(0, U_RETURN);
		note("tap Play/Pause: Return");
	}
}

static void handle(uint16_t now, int64_t t)
{
	uint16_t changed = now ^ prev;
	uint16_t before = prev;
	bool ignore = false;

	prev = now;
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
			end_switcher();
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
			}
		} else if (t - b->at < REPEAT_CAP_MS && t >= b->next) {
			if (m->fast.type != A_NONE && t - b->at >= m->fast_after_ms) {
				fire(&m->fast, NULL);
				b->next = t + m->fast_interval_ms;
			} else {
				fire(&m->tap, NULL);
				b->next = t + m->interval_ms;
			}
		}
	}
	if (switcher && t - switcher_at >= SWITCHER_CAP) {
		end_switcher();
	}
	if (active || switcher) {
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

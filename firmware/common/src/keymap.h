/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * The Siri Remote's buttons as keys. Every button but Siri has four states: tap, hold, and the same two while
 * Play/Pause is held (the layer). Play/Pause alone, tapped, is Return. Siri is the dictation key and lives in
 * siri_remote.c and clip_key.c; while it is down, or while the dictation key is still held for its tail, every other
 * button is ignored (the dictation key is a modifier: Back would become a word or line delete).
 *
 * The centre click held while the finger travels is a drag (keymap_drag_request, from the touchpad).
 *
 * The map is the Mac's, fixed in keymap.c for now. Safety: everything is released when keymap_reset() is called (pause,
 * a lost link), repeats stop after 10 s, and a switcher lets go of its modifier after 10 s. The app switcher (layer +
 * volume) holds Command while the layer is held, and only the volume rocker acts meanwhile; tab switching (volume)
 * holds Control until a pick, so apps with a recent-first tab list show it for as long as needed: a
 * Play/Pause or centre press picks and does nothing else, Power cancels (Escape), and any other button lets go of
 * Control before it acts.
 */

#ifndef SYNDACTYL_KEYMAP_H_
#define SYNDACTYL_KEYMAP_H_

#include <stdbool.h>
#include <stdint.h>

/* The remote's button bits (report 0xFB). */
#define REMOTE_TV     0x0001
#define REMOTE_VOL_UP 0x0002
#define REMOTE_VOL_DN 0x0004
#define REMOTE_CENTRE 0x0008
#define REMOTE_POWER  0x0010
#define REMOTE_SIRI   0x0020
#define REMOTE_BACK   0x0040
#define REMOTE_MUTE   0x0080
#define REMOTE_PLAY   0x0100
#define REMOTE_UP     0x0200
#define REMOTE_RIGHT  0x0400
#define REMOTE_DOWN   0x0800
#define REMOTE_LEFT   0x1000

struct keymap_output {
	/* Send one keyboard report: modifier bits (Left Control 0x01 ... Right GUI 0x80) and one key (0 for none). */
	int (*keys)(uint8_t modifiers, uint8_t key);
	/* Send one mouse report: button bits (1 left, 2 right). */
	int (*mouse)(uint8_t buttons);
	/* Whether the dictation key is down (a clip, or its tail): every button is ignored meanwhile. */
	bool (*dictation_down)(void);
	/* Show the status line (layer + TV hold). */
	void (*status)(void);
	/* A short note for the log: an action taken, the pocket lock. */
	void (*note)(const char *text);
	/* Optional (may be NULL): the pocket lock went on or off, to be kept across a restart (keymap_restore_pocket). */
	void (*pocket_changed)(bool on);
	/* Optional (may be NULL): one action taken, for a usage log: "button.gesture", with "L+" when on the layer, e.g.
	 * "mute.tap", "L+back.press", "centre.drag", "play.tap". A repeat counts once, at its press.
	 */
	void (*use)(const char *what);
	/* Optional (may be NULL): Play/Pause (the layer) went down or up; with it held the touchpad points freely, and the
	 * computer's snapping (mac/snap) stands aside.
	 */
	void (*layer_changed)(bool down);
};

void keymap_init(const struct keymap_output *out);

/* A button report from the remote (any thread). */
void keymap_buttons(uint16_t buttons);

/* Let go of everything: keys, repeats, the app switcher, a half-pressed Play/Pause. Buttons still held count again
 * only once released.
 */
void keymap_reset(void);

/* The touchpad saw the finger travel while the centre click is held: make it a drag (left button down until the click
 * comes up, Siri is pressed, a reset, or 30 s). Ignored unless the press is on the base layer and has not become its
 * hold (Return, at 0.4 s).
 */
void keymap_drag_request(void);

/* Tab switching is holding Control (the touchpad sends no scroll meanwhile: Control+scroll zooms). */
bool keymap_tab_switching(void);

/* Whether a drag holds the left button (the touchpad then moves the pointer while the click is down). */
bool keymap_dragging(void);

/* Whether Play/Pause is held as the layer (read when Siri goes down: the AI dictation key instead of the usual one). */
bool keymap_layer_held(void);

/* The pocket lock (layer + Power hold): every button but that chord and the status line (layer + TV hold) is
 * ignored, Siri included, until the same chord or 30 minutes. A computer waking does not end it: a closed Mac wakes in
 * the dark many times an hour.
 */
bool keymap_pocket_locked(void);

/* Put back the pocket lock saved before a restart (the receiver unplugged while locked stays locked, so the chord
 * always does the opposite of what it last did). The 30 minutes start again: the receiver has no clock while off.
 */
void keymap_restore_pocket(bool on);

#endif

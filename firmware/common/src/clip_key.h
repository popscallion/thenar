/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * The dictation key for a clip of audio, whichever handheld it came from: down the moment a clip starts; up once the
 * clip's audio has been passed on to the computer (or a wait has run out), plus a short tail. One key for the board, so
 * a clip from one handheld that starts while another's key is still waiting to come up takes the key over.
 */

#ifndef SYNDACTYL_CLIP_KEY_H_
#define SYNDACTYL_CLIP_KEY_H_

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

struct clip_key_ops {
	/* Audio still on its way to the computer. The key comes up once this is 0 (or the wait runs out), then a tail. */
	size_t (*pending)(void);
	/* Throw away whatever is still pending: the wait ran out. */
	void (*flush)(void);
	/* Press or release the dictation key. Returns 0 on success. */
	int (*key)(bool down);
};

/* Set where the key and the pending audio live. Call before the first clip. */
void clip_key_init(const struct clip_key_ops *ops);

/* A clip starts: cancel any release still waiting, and press the key. Returns the key's result. */
int clip_key_press(void);

/* The clip has ended: release the key once its audio has gone out, then the tail. */
void clip_key_release(void);

/* The same, but keep the key down at least hold_ms after the audio has gone out: a press within that time continues the
 * same dictation (the key never comes up). Used past the Siri Remote's 60 s limit, so one dictation spans presses.
 */
void clip_key_release_after(uint32_t hold_ms);

/* Whether the last clip_key_press() came while the previous clip's key was still down (it continued that dictation). */
bool clip_key_continued(void);

/* How long the key stays down after a clip's audio has gone out, in ms (default 200). */
void clip_key_set_tail_ms(uint32_t ms);
uint32_t clip_key_tail_ms(void);

#endif

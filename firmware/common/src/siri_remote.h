/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * Apple's 3rd-generation Siri Remote (A2854, USB-C) as a handheld: the board is the Bluetooth LE central the remote
 * pairs with. Holding the Siri button is a clip: the key goes down (clip_key.c), the remote's Opus audio frames go to the
 * sink as they arrive, and on release the key comes up once the last in-flight frames have arrived and gone out.
 * Needs CONFIG_BT_CENTRAL, CONFIG_BT_GATT_CLIENT, CONFIG_BT_GATT_AUTO_DISCOVER_CCC, CONFIG_BT_SMP and CONFIG_SETTINGS
 * (the remote's address is kept as "syn/remote/addr"), and clip_key_init() done by the board before the first clip.
 */

#ifndef SYNDACTYL_SIRI_REMOTE_H_
#define SYNDACTYL_SIRI_REMOTE_H_

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* The remote's audio: Opus, CELT-only wideband, 16 kHz mono, one 20 ms frame (320 samples) a notification. */
#define SIRI_REMOTE_SAMPLE_RATE_HZ 16000
#define SIRI_REMOTE_FRAME_SAMPLES  320

struct siri_remote_sink {
	/* A clip starts (the key goes down right after). */
	void (*clip_start)(uint32_t clip_id);
	/* One Opus frame (its TOC byte first), with the remote's 16-bit frame counter for spotting lost frames. */
	void (*frame)(uint32_t clip_id, uint16_t seq, const uint8_t *opus, size_t len);
	/* The clip has ended (the key comes up once the sink has passed its audio on). */
	void (*clip_end)(uint32_t clip_id);
	/* A short human-readable note about the remote: connected, paired, ready, a failure. */
	void (*note)(const char *text);
	/* Optional (may be NULL): every button report as it arrives, for a log; suppressed when it came in a window
	 * where reports are dropped (just after pairing).
	 */
	void (*buttons)(uint16_t buttons, bool suppressed);
	/* Optional (may be NULL): every touch report as it arrives (11 bytes for one finger, 18 for two), except while
	 * paused.
	 */
	void (*touch)(const uint8_t *data, uint16_t len);
	/* Optional (may be NULL): asked when the Siri button goes down; false and the press is ignored (a pocket lock). */
	bool (*dictation_allowed)(void);
	/* Optional (may be NULL): the link to the remote dropped (let go of any keys its buttons were holding). */
	void (*disconnected)(void);
	/* Optional (may be NULL): the remote's battery level, each reading: when it is ready and every 10 minutes. */
	void (*battery)(uint8_t percent);
};

enum siri_remote_state {
	SIRI_REMOTE_NONE,       /* no remote paired */
	SIRI_REMOTE_PAIRING,    /* scanning for a remote in pairing mode */
	SIRI_REMOTE_CONNECTING, /* connecting to the paired remote */
	SIRI_REMOTE_SETTING_UP, /* connected: encryption, discovery, subscriptions */
	SIRI_REMOTE_READY,      /* buttons and audio arriving */
};

struct siri_remote_stats {
	enum siri_remote_state state;
	bool paired;
	uint16_t buttons;
	uint32_t clips;
	uint32_t frames;
	uint32_t lost_frames;
	uint32_t bad_frames;
	uint32_t last_clip_id;
	bool paused;
	uint8_t battery; /* percent, as the remote last reported it; 0xFF not known */
};

/* Set the sink and, if a remote was paired before, start reconnecting to it. Call after bt_enable() and
 * settings_load().
 */
void siri_remote_start(const struct siri_remote_sink *sink);

/* Forget any paired remote and scan for one in pairing mode (hold Back and Volume Up on it for about 5 s) for
 * window_s seconds.
 */
void siri_remote_pair(uint32_t window_s);

/* Pause while the computer is not listening (asleep): button reports are dropped and a clip under way ends at once.
 * The link to the remote stays up. After the pause, a button already held when it ended counts only once every button
 * has been released, so a press is never taken up halfway.
 */
void siri_remote_set_paused(bool paused);

/* Experiments past the remote's 60 s audio limit, tried when its audio stops while Siri is still held: 0 nothing (the
 * default, not saved), 1 its audio notifications off and on again, 2 the unlock write again, 3 both. The results are
 * notes: "capfix ...", "audio back ...".
 */
void siri_remote_set_capfix(int mode);

/* One dictation across presses, past the remote's 60 s limit: after a press of min_ms or more (50 s by default), a
 * press within window_ms (2 s by default; 0 turns it off) carries on the same dictation.
 */
void siri_remote_set_stitch(uint32_t window_ms, uint32_t min_ms);

/* Forget the paired remote: disconnect, delete its bond and stop reconnecting. */
void siri_remote_forget(void);

const char *siri_remote_state_name(enum siri_remote_state state);

void siri_remote_get_stats(struct siri_remote_stats *stats);

#endif

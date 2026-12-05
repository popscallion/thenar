/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * The Siri Remote on this receiver (../../common/src/siri_remote.c): its buttons and touchpad go through the keymap and
 * touchpad engines to the USB keyboard and mouse (hid_out.c); holding Siri is a clip, its Opus frames decoded here and
 * played as the USB microphone (audio_out.c), with the dictation key held meanwhile. While the computer has suspended
 * USB (asleep), the remote is paused: its presses are dropped. Console commands: "remote", "touch", "dictation",
 * "status", "opus".
 */

#ifndef SYNDACTYL_REMOTE_H_
#define SYNDACTYL_REMOTE_H_

#include <stdbool.h>
#include <stddef.h>

/* Start: the keymap, the touchpad, the Opus decoder and the remote's link. Call after Bluetooth is enabled and the
 * settings are loaded. Returns 0 on success.
 */
int remote_init(void);

/* The clip key, for both handhelds (the watch link's sink): the dictation key, or Right Command (Raycast's dictation
 * to its AI) when the remote's Play/Pause is held as the layer at the press.
 */
int remote_clip_key(bool down);

/* Audio still to go out: what the microphone has buffered plus the remote's frames not yet decoded, in samples. */
size_t remote_pending(void);

#endif

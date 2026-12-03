/*
 * Copyright (c) 2026 The syndactyl authors
 * SPDX-License-Identifier: Apache-2.0
 *
 * A short log of events kept in memory with the board's uptime: links to the computer and the remote, the keyboard's
 * notifications, and every button report from the remote. It survives the computer not reading the serial port (asleep,
 * or the helper stopped), when lines sent out of the port are lost; the "events" command prints it afterwards.
 */

#ifndef SYNDACTYL_EVENTS_H_
#define SYNDACTYL_EVENTS_H_

/* Add one event (cut to about 60 characters); the oldest goes once the log is full. */
void event_add(const char *fmt, ...) __printf_like(1, 2);

/* Print every kept event, oldest first, as "SAY ev <seconds since boot> <text>" lines, then the uptime now. */
void events_print(void);

void events_clear(void);

#endif

#!/usr/bin/env python3
# Copyright (c) 2026 The syndactyl authors
# SPDX-License-Identifier: Apache-2.0
#
# A summary of the usage log the helper keeps (~/Library/Logs/syndactyl/usage.log): how often each of the remote's
# mappings was used, how much the touchpad was, how much was dictated, and how often editing followed a dictation.
# Meant to answer coarse questions (is the touchpad part of daily use; are the editing keys used right after dictating;
# which mappings never fire), not to rank mappings: some are rare by nature and still essential (KEEP below).
#
#   usage-report.py [LOG] [--since YYYY-MM-DD] [--until YYYY-MM-DD]
#
# Standard library only. Reads the log; writes nothing.

import argparse
import datetime as dt
import os
import statistics
import sys
from collections import Counter, defaultdict

# Every mapping the remote has (keymap.c), with what it does, so the ones never used show as zero.
MAPPINGS = {
    "tv.tap": "Mission Control",
    "tv.hold": "Raycast / Spotlight (Cmd+Space)",
    "L+tv.tap": "App Expose",
    "L+tv.hold": "the status line",
    "vol+.press": "previous tab",
    "vol-.press": "next tab",
    "L+vol+.press": "app switcher, next",
    "L+vol-.press": "app switcher, previous",
    "centre.tap": "click",
    "centre.hold": "Return",
    "centre.drag": "drag",
    "L+centre.tap": "right click",
    "L+centre.hold": "Return",
    "power.tap": "Escape",
    "power.hold": "lock screen",
    "L+power.tap": "close tab or window (Cmd+W)",
    "L+power.hold": "pocket lock",
    "siri.hold": "dictation",
    "L+siri.hold": "Raycast AI dictation",
    "back.press": "Backspace",
    "back.words": "Backspace held into word delete",
    "L+back.press": "Forward Delete",
    "L+back.words": "Forward Delete held into word delete",
    "mute.tap": "Paste",
    "mute.hold": "Raycast dictation history",
    "L+mute.tap": "Copy",
    "L+mute.hold": "Raycast clipboard history",
    "play.tap": "Return",
    "up.press": "arrow up",
    "right.press": "arrow right",
    "down.press": "arrow down",
    "left.press": "arrow left",
    "L+up.press": "select up (by paragraph)",
    "L+right.press": "select right (by word)",
    "L+down.press": "select down (by paragraph)",
    "L+left.press": "select left (by word)",
}

# Rare by nature, kept whatever their counts (L marks these; edit the set).
KEEP = {"L+tv.hold", "L+power.hold", "power.hold"}

# Editing actions, for "editing right after a dictation".
EDITING = {
    "back.press", "back.words", "L+back.press", "L+back.words", "centre.hold", "L+centre.hold", "play.tap",
    "up.press", "right.press", "down.press", "left.press", "L+up.press", "L+right.press", "L+down.press",
    "L+left.press", "mute.tap", "power.tap",
}
AFTER_S = 10.0  # an editing action this soon after a dictation ends counts as fixing it


def parse(path, since, until):
    """Yields (time, kind, rest) for each line in [since, until]."""
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            parts = line.rstrip("\n").split(" ", 2)
            if len(parts) < 3:
                continue
            try:
                t = dt.datetime.strptime(parts[0] + " " + parts[1], "%Y-%m-%d %H:%M:%S.%f")
            except ValueError:
                continue
            if since and t.date() < since or until and t.date() > until:
                continue
            kind, _, rest = parts[2].partition(" ")
            yield t, kind, rest


def touch_fields(rest):
    """'123 ms 45 px 6 scroll 0 circle drag' -> (ms, px, scroll, circle, drag)."""
    words = rest.split()
    vals = {}
    for i in range(0, len(words) - 1, 2):
        try:
            vals[words[i + 1]] = int(words[i])
        except ValueError:
            pass
    return vals.get("ms", 0), vals.get("px", 0), vals.get("scroll", 0), vals.get("circle", 0), "drag" in words


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("log", nargs="?", default=os.path.expanduser("~/Library/Logs/syndactyl/usage.log"))
    ap.add_argument("--since", type=dt.date.fromisoformat)
    ap.add_argument("--until", type=dt.date.fromisoformat)
    a = ap.parse_args()
    if not os.path.exists(a.log):
        sys.exit(f"no usage log at {a.log}")

    actions = Counter()
    days_used = defaultdict(set)
    touches = []  # (date, ms, px, scroll, circle, drag)
    dictations = []  # (time, seconds)
    events = []  # (time, action) for the editing measure
    days = set()
    for t, kind, rest in parse(a.log, a.since, a.until):
        days.add(t.date())
        if kind == "touch":
            touches.append((t.date(),) + touch_fields(rest))
        elif kind == "dictation":
            try:
                dictations.append((t, float(rest.split()[0])))
            except (ValueError, IndexError):
                pass
        else:
            actions[kind] += 1
            days_used[kind].add(t.date())
            events.append((t, kind))

    if not days:
        print("the usage log has nothing in that range")
        return
    span = (min(days), max(days))
    nd = len(days)
    print(f"Usage {span[0]} to {span[1]}: {nd} day(s) with any use")
    print()

    # Dictation.
    lengths = [s for _, s in dictations]
    if lengths:
        capped = sum(1 for s in lengths if s >= 59.0)
        print(f"Dictation: {len(lengths)} clips, {sum(lengths) / 60:.1f} min, median {statistics.median(lengths):.1f} s, "
              f"{capped} at the 60 s cap; {actions['siri.hold']} plain, {actions['L+siri.hold']} to Raycast AI")
    else:
        print("Dictation: none logged")

    # Editing right after a dictation.
    ends = sorted(t for t, _ in dictations)
    edits_after = edits_other = 0
    fixed = set()
    for t, kind in events:
        if kind not in EDITING:
            continue
        near = [e for e in ends if dt.timedelta(0) <= t - e <= dt.timedelta(seconds=AFTER_S)]
        if near:
            edits_after += 1
            fixed.add(near[-1])
        else:
            edits_other += 1
    if ends:
        print(f"Editing from the remote within {AFTER_S:.0f} s of a dictation ending: {edits_after} actions, after "
              f"{len(fixed)} of {len(ends)} dictations ({100 * len(fixed) / len(ends):.0f}%); {edits_other} editing "
              f"actions at other times")
    print()

    # Touchpad.
    moving = [x for x in touches if x[2] or x[3] or x[4]]
    if touches:
        tdays = len({x[0] for x in moving})
        print(f"Touchpad: {len(touches)} touches, {len(moving)} that moved or scrolled, on {tdays} of {nd} days; "
              f"{sum(x[1] for x in moving) / 1000:.0f} s touching; pointer {sum(x[2] for x in moving)} px; "
              f"finger scroll {sum(x[3] for x in moving)} steps; edge scroll {sum(x[4] for x in moving)} steps; "
              f"{sum(1 for x in touches if x[5])} drags")
    else:
        print("Touchpad: no touches logged")
    print()

    # Mappings, busiest first; never-used ones last.
    print(f"{'mapping':<15} {'uses':>5} {'days':>5}  what it does")
    for name, n in sorted(actions.items(), key=lambda kv: -kv[1]):
        if name in ("siri.hold", "L+siri.hold"):
            continue
        keep = "  (keep)" if name in KEEP else ""
        print(f"{name:<15} {n:>5} {len(days_used[name]):>5}  {MAPPINGS.get(name, '?')}{keep}")
    never = [m for m in MAPPINGS if m not in actions and m not in ("siri.hold", "L+siri.hold")]
    if never:
        print()
        print("Never used in this range:")
        for name in never:
            keep = "  (keep)" if name in KEEP else ""
            print(f"  {name:<15} {MAPPINGS[name]}{keep}")


if __name__ == "__main__":
    main()

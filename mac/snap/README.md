# syndactyl-snap

Selection snapping for the remote's pointer on macOS. While the thumb is on the remote's touchpad, and for a second
after it lifts, the nearest clickable thing within a short reach of the pointer is outlined, and a click lands on it.
Over text, documents and images a click lands exactly where the pointer is. The pointer moves as it always does (the
receiver is an ordinary USB mouse, with macOS acceleration); only where a click lands changes.

It learns that the thumb is on the touchpad from the receiver's helper (`../../firmware/receiver-c6/host`), which posts
a notification for each touch the board reports.

- `build.sh`: builds `syndactyl-snap.app` here (signed ad hoc unless `SIGN_IDENTITY` names an identity; with an ad-hoc
  signature macOS asks for Accessibility permission again after each rebuild).
- `install.sh`: copies it to `~/Library/Application Support/syndactyl/` and starts it at login; `install.sh remove`
  stops it. The first start asks for Accessibility permission (System Settings, Privacy & Security, Accessibility;
  on macOS 27 the list is called "Device Control and Data Access"). A rebuild signed ad hoc needs it granted again:
  remove the old entry and add the new app.
- Settings, read every second: `defaults write org.syndactyl.snap reach 40` (points), `linger 1.0` (seconds after a
  lift), `hold 40` (milliseconds a click waits for its button-up), `enabled 1`, `log 1` (each change of target to
  `~/Library/Logs/syndactyl/snap.log`).
- Directional selection: a fast, steady move makes the highlight run ahead of the pointer along the move, so a flick
  selects the next target that way, and a click lands on it (the pointer then jumps there). Slow moves snap to the
  nearest target, as before. `ahead 120` (points the highlight may run ahead; 0 turns this off), `settle 0` (seconds a
  run-ahead highlight stays when the pointer stops short; 0, it stays until the pointer moves into another target),
  `line 1` (the beam: an arrow from the pointer along its motion, as long as the lookahead, faint while slow and full
  once the highlight runs ahead), `ghost 1` (a faint dashed outline on the next target
  that way while moving). A click with the pointer on editable text always lands exactly there. A touch on
  the Mac's own trackpad stops snapping at once; another app coming forward clears the highlight.
- Walking (`walk 1`, the default; `walk 0` goes back to the lookahead above): a fast, steady move lines up every target
  ahead along its direction, up to `far 800` points, and the pointer's travel along that line steps through them in
  order. The next target costs `step 30` of travel, each one after `decay 0.85` times the one before (even where targets sit closer than that; the highlight may fall behind the pointer, and
  a rest brings the pointer to it), and empty space between targets is covered `gain 6` times faster than the pointer
  moves. The line stays while the pointer keeps to it, at any speed, so a small move on or back steps one target on or
  back; drifting off it, a lift, or a fast move another way ends it.
- Always (`always 1`, the default): while the thumb is on the touchpad something is always outlined, the nearest target
  within 400 points, over text, documents and images too; only editable text is exact (no outline, the click lands where
  the pointer is). `always 0` goes back to snapping within `reach` only. Jump (`jump 1`): when a walk comes to rest (no
  movement for 150 ms) or the thumb lifts, the pointer moves onto the outlined target, so what is under the pointer is
  what is outlined.
- Levels: a walk climbs out through containers. It first visits what lies ahead inside the smallest thing round the
  pointer (a row's own buttons), then inside the pane it scrolls in, then the window, then the rest of the screen. After
  a jump, a straight nudge of 16 points starts a walk from the target the pointer rests on, one target a nudge. A modal
  sheet is the outer limit: only what is in it counts. Over editable text only a flick of `textflick 1600` points a second or more
  starts a walk, and it skips the text's own buttons; slower moves there place the caret.
- No outline while a scroll moves the page; the screen is read again 300 ms after it stops.
- Focus (`focus 1`, the default): while the thumb is on the touchpad, the remote's movement moves focus, not the
  pointer: snap takes the movement out of the event stream and places the pointer on the outlined target (where nothing
  is outlined, on the point the movement has reached; `focusgain 1` scales it). Over editable text the pointer moves
  freely. Precision: with Play/Pause held the touchpad moves the pointer freely, nothing is outlined, and a click lands
  exactly (the receiver announces the layer; the helper passes it on). `focus 0` goes back to moving the pointer.
- Raw input: focus is moved by the receiver's own movement, read from it as a HID device (before macOS accelerates it,
  and only the remote's), when Input Monitoring is allowed; otherwise by the pointer events' deltas.
- The trail: in focus mode the next three targets along a walk are outlined, each fainter; the beam shows only while
  Play/Pause is held (precision).
- Lines cross windows: the menu bar, the Dock and up to two other visible windows within the walk's reach are read with
  the window under the pointer.
- A target is outlined only if the app finds it at its own centre (so not when an overlay or another part of the
  window covers it); a scroll throws away everything read before it.
- The outline: `color` (hex, `FF9F0A` orange by default), `width` (points, 2), `halo` (the dark edge's opacity, 0 to 1,
  0.55). Read every redraw; no restart needed.

Licence: Apache-2.0 (`../../LICENSE`).

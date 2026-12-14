# syndactyl-snap

Focus for the remote's pointer on macOS. While the thumb is on the remote's touchpad, and for a second after it lifts,
a target is outlined and the pointer is placed on it. A press lands where the pointer is, never anywhere else.

It learns that the thumb is on the touchpad from the receiver's helper (`../helper`), which posts a notification for
each touch the board reports, and from the receiver's own movement, read as a HID device.

- `build.sh`: builds `syndactyl-snap.app` here (signed ad hoc unless `SIGN_IDENTITY` names an identity; with an ad-hoc
  signature macOS asks for Accessibility permission again after each rebuild).
- `install.sh`: copies it to `~/Library/Application Support/syndactyl/` and starts it at login; `install.sh remove`
  stops it. The first start asks for Accessibility permission (System Settings, Privacy & Security, Accessibility;
  on macOS 27 the list is called "Device Control and Data Access"). A rebuild signed ad hoc needs it granted again:
  remove the old entry and add the new app.
- Settings, read every second (`defaults write org.syndactyl.snap NAME VALUE`): `enabled 1`, `log 1` (each change of
  target and each press to `~/Library/Logs/syndactyl/snap.log`), `textleak 10`, `cursorlag 35`, `liftwait 150`,
  `walkall 0`, described below. Everything else is fixed in the code.
- While the thumb is on the touchpad the remote's movement does not move the pointer. Its travel goes into one running
  total per axis, draining in 250 ms (as input arrives, and every frame), and a total that reaches the cost of the next
  target that way steps the outline there: along a row, or to the next row (the nearest that shares the column). A step
  costs 30 points of travel plus the empty space crossed over 6; targets up to 800 points away count, and an empty
  stretch longer than 150 points is a stop of its own (a pane, boxed when the app reports one). Leaving a pane or a
  window costs nothing extra. The pointer is placed on the outlined target (`cursorlag` ms after the outline moves, so
  the two arrive together). A first touch with nothing outlined outlines the nearest target within 80 points; with
  nothing that near the pointer moves freely, or, with `walkall 1`, focus rests where the pointer is and walks from
  there. After a lift the outlined target stays for a second, unchanged.
- Editable text: the pointer moves freely there (slow moves place the caret) and nothing is outlined. The travel still
  adds up, draining in `textleak` ms, so only a quick deliberate move steps out, past the field's own buttons.
- Precision: with Play/Pause held the touchpad moves the pointer freely, nothing is outlined, and a beam shows where the
  pointer is heading. The receiver announces the layer; the helper passes it on.
- A faint outline on the next target along the leading axis, stronger as its total nears the cost.
- A lift followed by a touch within `liftwait` ms is a blip in the touch reports, not a lift (0: every lift ends the
  touch at once; the receiver debounces lifts too). A touch on the Mac's own trackpad stops snapping at once; another
  app coming forward clears the outline, and a read of the screen begun before it is dropped.
- Raw input: focus is moved by the receiver's own movement (before macOS accelerates it, and only the remote's) when
  Input Monitoring is allowed; otherwise by the pointer events' deltas.
- No outline while a scroll moves the page; the screen is read again 300 ms after it stops.
- Steps cross windows: the menu bar, the Dock, and in each of the four directions the first other window on top along
  the way, are read with the window under the pointer. A modal sheet is the outer limit: only what is in it counts.
- A target is outlined only if the app finds it at its own centre (so not when an overlay or another part of the
  window covers it); a scroll throws away everything read before it.
- Text recognition reads the window under the pointer as its own image (never the screen over its frame, so a window
  in front is not read as its text). Its text names unnamed targets; where accessibility finds little, its lines become
  targets, for walking only in the window under the pointer. The text of every window read is kept, by window.
- The outline: `color` (hex, `FF9F0A` orange by default), `width` (points, 2), `halo` (the dark edge's opacity, 0 to 1,
  0.55). Read every redraw; no restart needed.

Licence: Apache-2.0 (`../../LICENSE`).

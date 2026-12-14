# syndactyl-snap

Selection snapping for the remote's pointer on macOS. While the thumb is on the remote's touchpad, and for a second
after it lifts, a target is outlined and a click lands on it. Over editable text a click lands exactly where the
pointer is.

It learns that the thumb is on the touchpad from the receiver's helper (`../helper`), which posts a notification for
each touch the board reports, and from the receiver's own movement, read as a HID device.

- `build.sh`: builds `syndactyl-snap.app` here (signed ad hoc unless `SIGN_IDENTITY` names an identity; with an ad-hoc
  signature macOS asks for Accessibility permission again after each rebuild).
- `install.sh`: copies it to `~/Library/Application Support/syndactyl/` and starts it at login; `install.sh remove`
  stops it. The first start asks for Accessibility permission (System Settings, Privacy & Security, Accessibility;
  on macOS 27 the list is called "Device Control and Data Access"). A rebuild signed ad hoc needs it granted again:
  remove the old entry and add the new app.
- Settings, read every second: `defaults write org.syndactyl.snap reach 40` (points), `linger 1.0` (seconds after a
  lift), `hold 40` (milliseconds a click waits for its button-up), `enabled 1`, `log 1` (each change of target to
  `~/Library/Logs/syndactyl/snap.log`).
- Focus (`focus 1`, the default): while the thumb is on the touchpad the remote's movement does not move the pointer.
  Its travel goes into one running total per axis, draining with `gridleak 250` (ms), and a total that reaches the cost
  of the next target that way steps the outline there: along a row, or to the next row (the nearest that shares the
  column). A step costs `step 30`, plus the empty space crossed over `gain 6`, plus `leave 1` steps to leave a container
  (a pane, the window); targets up to `far 800` points away count, and an empty stretch longer than `gapstop 150` points
  is a stop of its own. `focusgain 1` scales the travel. The pointer is placed on the outlined target (`cursorlag 20`
  ms after the outline moves, so the two arrive together). A first touch with nothing outlined, and the linger after a
  lift, outline the nearest target (`always 1`: within `rest 80` points; `always 0`: within `reach`). `focus 0` goes
  back to moving the pointer, with the nearest target outlined.
- Editable text: the pointer moves freely there (slow moves place the caret) and nothing is outlined. The travel still
  adds up, draining in `textleak 30` (ms), so only a quick deliberate move steps out, past the field's own buttons.
- Precision: with Play/Pause held the touchpad moves the pointer freely, nothing is outlined, a click lands exactly,
  and the beam (`line 1`) shows where the pointer is heading. The receiver announces the layer; the helper passes it on.
- `ghost 1`: a faint outline on the next target along the leading axis, stronger as its total nears the cost.
- A lift followed by a touch within 150 ms is a blip in the touch reports, not a lift. A touch on the Mac's own trackpad stops
  snapping at once; another app coming forward clears the outline.
- Raw input: focus is moved by the receiver's own movement (before macOS accelerates it, and only the remote's) when
  Input Monitoring is allowed; otherwise by the pointer events' deltas.
- No outline while a scroll moves the page; the screen is read again 300 ms after it stops.
- Steps cross windows: the menu bar, the Dock and up to two other visible windows within `far` are read with the window
  under the pointer. A modal sheet is the outer limit: only what is in it counts.
- A target is outlined only if the app finds it at its own centre (so not when an overlay or another part of the
  window covers it); a scroll throws away everything read before it.
- The outline: `color` (hex, `FF9F0A` orange by default), `width` (points, 2), `halo` (the dark edge's opacity, 0 to 1,
  0.55). Read every redraw; no restart needed.

Licence: Apache-2.0 (`../../LICENSE`).

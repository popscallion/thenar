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
- The outline: `color` (hex, `FF9F0A` orange by default), `width` (points, 2), `halo` (the dark edge's opacity, 0 to 1,
  0.55). Read every redraw; no restart needed.

Licence: Apache-2.0 (`../../LICENSE`).

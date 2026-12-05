# Receiver prototype

One Seeed XIAO nRF52840 Sense plugged into the computer, acting as the receiver: a single USB device that is a
microphone, a keyboard and a serial console, fed over Bluetooth LE by a handheld. The computer sees an ordinary
microphone and an ordinary keyboard.

The first handheld is the watch test app (`../../watch/`): each clip the watch sends arrives as audio in the
microphone, with F18 held down for the clip. F18 goes down the moment a clip starts, and comes up once the clip's audio
has played out, plus a short tail (200 ms by default). Audio that arrives before the computer opens the microphone is
kept (up to 2 s) and played in order, so the start of a clip is not lost.

The watch app cannot tell this board from the Mac test receiver: both offer the same Bluetooth service and packets
(`../../watch/Shared/LinkProtocol.swift`). Run one or the other, not both.

## Build

With a [Zephyr](https://docs.zephyrproject.org/latest/develop/getting_started/index.html) workspace (tested with
Zephyr v4.5.0 and Zephyr SDK 1.0.1):

    west build -b xiao_ble/nrf52840/sense path/to/syndactyl/firmware/receiver

## Flash

As for the tethered prototype: the first time, double-tap the reset button, then
`path/to/syndactyl/firmware/scripts/flash-uf2.sh build/zephyr/zephyr.uf2 --match "syndactyl receiver"`. After that
no button presses are needed.

## After flashing

macOS may take the board for a new device after a flash that changes its USB layout (classes or interfaces added,
removed or reordered), and a dictation app's microphone list then shows a second "syndactyl receiver": choose the
current one.

## Check

- The computer lists "syndactyl receiver" as a sound input and a keyboard. macOS may open its keyboard set-up
  assistant the first time; it can be closed.
- On the serial console (on macOS, `/dev/cu.usbmodem*`):
  - `key tap` taps F18 (`key tap 500` holds it for 500 ms; `key down`, `key up`).
  - `link` shows the Bluetooth link, the audio buffer and the key.
  - `tail 300` sets how long F18 stays down after a clip's audio.
- With a dictation app's shortcut set to F18, `key tap` starts it, and a clip from the watch is dictated.

Licence: Apache-2.0 (`../LICENSE`).

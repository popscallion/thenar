# Receiver stand-in on an ESP32-C6

A Seeed XIAO ESP32-C6 acting as the receiver, for testing the radio side until a board that can be a USB device is at
hand. It takes clips from two handhelds over Bluetooth LE: the watch test app (`../../watch/`), like the nRF52840
receiver (`../receiver/`), and Apple's 3rd-generation Siri Remote (see "The Siri Remote" below). It gets each clip to
the computer in two halves:

- **The key, as a Bluetooth keyboard.** The ESP32-C6's USB port is wired inside the chip as a serial and debugging
  port, so it cannot present itself as a USB keyboard or microphone. Instead the board is also a Bluetooth LE keyboard
  that the computer pairs with once. F18 goes down when a clip starts and comes up after the clip's audio has gone out,
  plus a short tail (200 ms by default). To the computer this is a real keyboard, as a USB one would be.
- **The audio, through a helper.** Each clip leaves the USB serial port as text lines (`SYN START`, then `SYN AUD`
  lines with the watch's audio or `SYN OPUS` lines with the remote's, then `SYN STOP`). A small helper on the computer,
  `host/syndactyl-c6-bridge`, decodes them (the remote's Opus with macOS's own decoder) and plays them into a virtual
  audio device ("BlackHole 2ch" by default), which the dictation app uses as its microphone.

The board takes two Bluetooth connections from centrals at once, the watch and the computer's keyboard connection, and
makes a third itself, to the Siri Remote.

## Build

With a [Zephyr](https://docs.zephyrproject.org/latest/develop/getting_started/index.html) workspace (tested with
Zephyr v4.5.0 and Zephyr SDK 1.0.1, which needs its RISC-V toolchain: `setup.sh -t riscv64-zephyr-elf`). Zephyr's
Bluetooth build for Espressif chips checks that every Espressif binary library is present, so fetch them all first:

    west blobs fetch hal_espressif
    west build -b xiao_esp32c6/esp32c6/hpcore path/to/syndactyl/firmware/receiver-c6

The helper, on a Mac with Xcode or its command-line tools:

    path/to/syndactyl/firmware/receiver-c6/host/build.sh

## Flash

With esptool installed where the board is plugged in:

    path/to/syndactyl/firmware/scripts/flash-esp.sh build/zephyr/zephyr.bin

The flash address and settings come from the build's `runners.yaml`. For a board plugged into another computer, add
`--ssh HOST`.

## Pair the keyboard

On the Mac: System Settings, Bluetooth, then "syndactyl receiver C6", Connect. No code is asked for. macOS may open its
keyboard set-up assistant; it can be closed. The pairing is kept across resets; `unpair` (below) forgets it.

## Run the helper

    host/syndactyl-c6-bridge

It finds the board's port (or give it, e.g. `/dev/cu.usbmodem101`), plays clips into "BlackHole 2ch" (`--device`
picks another; `--list` shows the names) and prints a line per clip. In the dictation app, choose "BlackHole 2ch" as
the microphone and F18 as the shortcut.

## Check

Type these into the helper (they go to the board, a line each); answers come back as "board: ..." lines:

- `key tap` taps the dictation key over Bluetooth (`key tap 500` holds it 500 ms; `key down`, `key up`). With the
  dictation app's shortcut set to that key, this starts it.
- `key use f18` or `key use ropt` chooses the dictation key: F18, or Right Option on its own (a lone modifier, as a
  real Right Option key sends). The choice is kept across restarts; F18 is the default.
- `stats` shows the connections, the watch link's counters and the key.
- `tail 300` sets how long F18 stays down after a clip's audio.
- `unpair` forgets every bond: paired computers and the remote.
- `remote` shows the remote's state; `stats` includes it.

Then a clip from the watch is dictated: the key from the board, the audio through the helper.

## The Siri Remote

Apple's 3rd-generation Siri Remote (A2854, the USB-C one; the 4th generation of late 2026 speaks something nobody has
decoded yet) can be the handheld: hold its Siri button, speak, release.

1. Pair it once: type `remote pair` into the helper, then hold **Back and Volume Up** on the remote for about 5 s, next
   to the board. The remote only lets an unknown device connect in this pairing mode. The board takes the first HID
   device it hears close by, checks for Apple's own service, bonds, and says `remote: ready`. `remote pair 300` keeps
   the window open 300 s instead of 120. Pairing it here unpairs it from an Apple TV it was paired with.
2. Use it: hold the Siri button and speak. F18 goes down at the press; the remote's audio comes through the helper;
   after release the board waits until no audio has arrived for 300 ms (the remote's last 100 to 160 ms is still in
   flight when the button comes up), then the key comes up once the audio has gone out, plus the tail.
3. The board stays connected to the remote all the time, on a low-power link (7.5 to 15 ms interval, latency 400): if
   the remote has been disconnected for more than about 30 s, the press that wakes it arrives without saying which
   button it was. After a reset the board reconnects to the paired remote by itself. `remote forget` forgets it.

Where this comes from: SiriRemoteESP (github.com/Jakkumn/SiriRemoteESP, MIT), which runs this remote from an ESP32-S3,
and the notes of the siri-remote Linux project and SayAll (both GPL-3.0; read for facts, no code taken). Details are in
`../common/src/siri_remote.c`.

**Untested with a real remote so far.** Built and checked: the firmware compiles; the helper's Opus decoding was checked
end to end by encoding a test signal with macOS's encoder in the remote's frame format (CELT-only, 16 kHz, 20 ms) and
feeding it through as `SYN OPUS` lines. What only a remote can settle: that pairing and bonding complete with this
board; that the unlock write (F0 00 to the first non-notifying Report) is the one this remote wants (the Linux project
writes a single AF byte to every writable non-input Report instead); that the second-encryption wait keeps the waking
press; that the low-power link holds; and how the remote's whispering sounds.

Licence: Apache-2.0 (`../LICENSE`); `src/hog.c` is adapted from a Zephyr sample, also Apache-2.0.

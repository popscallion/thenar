# Receiver stand-in on an ESP32-C6

A Seeed XIAO ESP32-C6 acting as the receiver, for testing the radio side until a board that can be a USB device is at
hand. It receives the watch test app's clips over Bluetooth LE (`../../watch/`), like the nRF52840 receiver
(`../receiver/`), and gets them to the computer in two halves:

- **The key, as a Bluetooth keyboard.** The ESP32-C6's USB port is wired inside the chip as a serial and debugging
  port, so it cannot present itself as a USB keyboard or microphone. Instead the board is also a Bluetooth LE keyboard
  that the computer pairs with once. F18 goes down when a clip starts and comes up after the clip's audio has gone out,
  plus a short tail (200 ms by default). To the computer this is a real keyboard, as a USB one would be.
- **The audio, through a helper.** Each clip leaves the USB serial port as text lines (`SYN START`, `SYN AUD` with the
  audio, `SYN STOP`). A small helper on the computer, `host/syndactyl-c6-bridge`, decodes them and plays them into a
  virtual audio device ("BlackHole 2ch" by default), which the dictation app uses as its microphone.

The board takes two Bluetooth connections at once: the watch, and the computer's keyboard connection.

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

- `key tap` taps F18 over Bluetooth (`key tap 500` holds it 500 ms; `key down`, `key up`). With the dictation app's
  shortcut set to F18, this starts it.
- `stats` shows the connections, the watch link's counters and the key.
- `tail 300` sets how long F18 stays down after a clip's audio.
- `unpair` forgets every paired computer.

Then a clip from the watch is dictated: the key from the board, the audio through the helper.

Licence: Apache-2.0 (`../LICENSE`); `src/hog.c` is adapted from a Zephyr sample, also Apache-2.0.

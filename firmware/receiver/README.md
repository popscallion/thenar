# Receiver

One Seeed XIAO nRF52840 Sense plugged into the computer: a single USB device that is a microphone, a keyboard and
mouse, and two serial ports (a console and a data port). It is fed over Bluetooth LE by a handheld: a 3rd-generation
Apple Siri Remote, or the watch test app (`../../watch/`). The computer sees an ordinary microphone, keyboard and mouse;
nothing needs installing for those.

## What it does

- **Dictation from the Siri Remote.** The board is the remote's central (bonded, the bond kept in flash). Holding
  Siri holds the dictation key (Right Option by default, or F18), and the remote's audio (Opus, CELT-only, 16 kHz mono,
  20 ms frames) is decoded on the board with libopus and played as the USB microphone. Audio that arrives before the
  computer opens the microphone is kept (up to 2 s) and played in order, so the first words are not lost; the key comes
  up once the audio has gone out, plus a short tail. With Play/Pause held at the press, Right Command is held instead
  (for an app's second dictation shortcut).
- **Buttons and touchpad.** The remote's buttons go through the keymap (`../common/src/keymap.c`: tap, hold and a
  layer on Play/Pause; repeats; app and tab switchers; a pocket lock) and its touchpad through
  `../common/src/touchpad.c` (pointer, scroll round the rim, drag with the click held) to one USB HID device with three
  reports: a keyboard (with Apple's fn key), consumer keys, and a five-button mouse with both scroll directions.
- **Past the remote's 60 s limit.** The remote stops its audio after 3,000 frames (60 s) a press, whatever the receiver
  asks. After a press of 50 s or more, pressing again within 2 s carries on the same dictation (`stitch`).
- **The board's own microphone.** When the computer opens the microphone with no remote press under way (dictation
  started from the computer's own keyboard), the board's PDM microphone feeds it instead of silence (`fallback`). It is
  high-passed at 100 Hz, with 12 dB of gain (`micgain`).
- **Asleep.** While the computer has USB suspended, the remote's presses are dropped.
- **The watch link.** A clip from the watch test app plays as the microphone with the dictation key held, as with the
  remote. The watch cannot tell this board from the Mac test receiver; run one or the other.

## Build

With a [Zephyr](https://docs.zephyrproject.org/latest/develop/getting_started/index.html) workspace (tested with
Zephyr v4.5.0 and Zephyr SDK 1.0.1) and libopus, which is not in this repository: clone it once into the workspace,

    git clone --depth 1 --branch v1.6.1 https://github.com/xiph/opus <workspace>/modules/lib/opus

(or pass `-DOPUS_DIR=<path>`), then apply the patches in `../patches/zephyr/` to the workspace's Zephyr tree (see the
README there) and build:

    west build -b xiao_ble/nrf52840/sense path/to/syndactyl/firmware/receiver

## Flash

The first time, double-tap the reset button (the factory sketch ignores the software restart), then
`path/to/syndactyl/firmware/scripts/flash-uf2.sh build/zephyr/zephyr.uf2 --match "syndactyl receiver"`. After that no
button presses are needed: the script restarts the board into its bootloader with a 1200-baud touch on the console. If a
program on the computer holds the console open (the helper below), stop it first: the touch needs the port to close.

## After flashing

macOS may take the board for a new device after a flash that changes its USB layout (classes or interfaces added,
removed or reordered), and a dictation app's microphone list then shows a second "syndactyl receiver": choose the
current one.

## Pairing the remote

On the console, `remote pair` (a 2-minute window), then hold Back and Volume Up on the remote for about 5 s, next to the
board. A device the remote is also paired with (an Apple TV) can take it back while that device is on.

## The computer side (optional)

The helper in `../receiver-c6/host` (macOS) reads both of the board's serial ports while it runs: the console into
`~/Library/Logs/syndactyl/sense.log`, its usage lines into `usage.log` (`usage-report.py` sums them up), the remote's
battery into `battery.log`, and the microphone benchmark's recordings into `bench/`. It also plays a sound before the
remote's 60 s limit: one tick 50 s into a press, three at 55 s (let go and press again to carry on). The receiver works
without it.

## Console commands

On the console (on macOS, the first of its `/dev/cu.usbmodem*` ports), in Zephyr's shell:

- `boot`: each start-up step's result, and whether the last restart was a crash (it restarts at once and keeps the
  reason).
- `remote [pair [s] | forget | capfix 0-3]`: the remote's state; pairing; forgetting it; `capfix` tries a restart when
  its audio stops at the limit (none measured to work).
- `stitch [window_ms [min_ms]]`, `dictation [use ropt | f18]`, `touch [NAME VALUE]`, `micgain [dB]`,
  `fallback [on | off]`: the settings above.
- `status`, `presses` (each press's microphone delay, buffer peak and dropped audio), `opus` (decode time per frame and
  the decoder's stack), `conns` (Bluetooth connections), `link` (the watch link and the audio buffer).
- `bench [on | off]`: each remote press also sends the remote's audio and the board's microphone out of the data port,
  for comparing the two (`tools/mic_bench.py`).
- `key tap [ms]`, `key down`, `key up`, `tail [ms]`: the dictation key by hand.

Licence: Apache-2.0 (`../LICENSE`).

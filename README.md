# thenar

A 3rd-generation Apple Siri Remote, used as a Mac's dictation button, keyboard and pointer. (The thenar is the pad
of muscle at the base of the thumb.)

A small board plugged into the Mac connects to the remote over Bluetooth LE. The Mac sees an ordinary USB microphone,
keyboard and mouse: hold Siri and speak, and any dictation program that takes a hotkey hears the remote's microphone.
The remote's buttons are keys and its touchpad is a pointer. An optional Mac program, snap, moves the pointer from
one button, link or field to the next, so the touchpad can be used without aiming.

## Layout

- `firmware/receiver/`: the board, a Seeed XIAO nRF52840 Sense running Zephyr. Its README covers building, flashing,
  pairing the remote, and the console commands.
- `firmware/common/`: the remote's Bluetooth protocol, the keymap and the touchpad.
- `firmware/patches/zephyr/`: one change to Zephyr the firmware needs.
- `firmware/scripts/`: flashing over the board's UF2 bootloader.
- `mac/helper/`: keeps the board's logs and tells snap when the thumb is on the touchpad. The board works without it.
- `mac/snap/`: focus for the remote's pointer (macOS 14 or later).

## License

MIT-0 (`LICENSE`), except the parts that come from Zephyr, which stay Apache-2.0 like Zephyr (license text:
`firmware/patches/zephyr/LICENSE`): the Zephyr patches; `firmware/common/src/usb_device.c`, adapted from a Zephyr
sample; and `firmware/receiver/src/mic_in.c` and `firmware/receiver/app.overlay`, whose microphone set-up follows
Zephyr's DMIC sample.

libopus, which the firmware builds against, is not in this repository; it is BSD-3-Clause.

How this is shared: `PROPAGULE.md`.

# Changes to Zephyr this firmware needs

Apply each patch here to the Zephyr tree of the workspace before building (from the workspace's `zephyr` folder:
`git apply path/to/thenar/firmware/patches/zephyr/*.patch`). Each says why it exists and when it can go.

- `0001-usb-device_next-cdc_acm-restart-transfers-on-resume.patch`: after the computer suspends USB (it sleeps, or turns
  its display off), the USB serial driver resumed without queuing a transfer either way, so the console stopped printing
  and stopped taking commands while the keyboard, mouse and microphone carried on; only a reset brought it back. On
  resume the driver now restarts both directions, as it does when the configuration is first enabled. Written against
  Zephyr 41d10b59730 (2026-10-28); upstream main still has the gap on 2026-12-10. Drop it when upstream restarts
  transfers in `usbd_cdc_acm_resumed`.

The patches here change Zephyr, so they are Apache-2.0 like Zephyr itself (`LICENSE`), not MIT-0 like the rest of
this repository.

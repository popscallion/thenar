# Receiver stand-in on an ESP32-C6 (retired)

A Seeed XIAO ESP32-C6 once stood in for the receiver while no board that can be a USB device was at hand: a Bluetooth
LE keyboard for the dictation key, with the audio sent over its USB serial port to a helper on the Mac that played it
into a virtual audio device. The receiver is now the XIAO nRF52840 Sense (`../receiver/`), a USB microphone and
keyboard itself, so the C6 board is a spare and its firmware was removed on 2026-12-14. It is in the git history
before that date (`git log -- firmware/receiver-c6`).

The Mac helper written for it lives on, reduced to what the Sense receiver needs, in `../../mac/helper/`.

#!/usr/bin/env bash
# Copyright (c) 2026 The syndactyl authors
# SPDX-License-Identifier: Apache-2.0
#
# Flash a Zephyr build onto an Espressif board (an ESP32-C6 here) through its USB serial port, plugged into this
# computer or into another one reached over ssh. Needs esptool where the board is plugged in.
#
#   flash-esp.sh BUILD/zephyr/zephyr.bin [--ssh HOST] [--port PORT]
#
#   --ssh HOST    the board is plugged into HOST (macOS or Linux): the image and this script go there over ssh.
#   --port PORT   the board's USB serial port, when there is more than one candidate (/dev/cu.usbmodem*, /dev/ttyACM*).
#
# The flash address and the flash size, frequency and mode come from runners.yaml beside the image, which the Zephyr
# build writes, so they always match the build. Exit codes: 0 flashed; 2 bad arguments, no runners.yaml, or no single
# serial port; 3 no esptool where the board is; 4 flashing failed; 6 (with --ssh) no result came back from HOST.

set -u

# Run on the far end of --ssh, report the result as the last line of output: Tailscale SSH to a Mac reports exit status 0
# whatever the command did (tailscale/tailscale#18256), so the exit status cannot carry it.
for a in "$@"; do [ "$a" = --local ] && trap 'printf "flash-esp result: %s\n" "$?"' EXIT; done

usage() { sed -n '8,11p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

image="" host="" port="" local_mode=0 address="" fsize="" ffreq="" fmode=""
while [ $# -gt 0 ]; do
	case "$1" in
	--ssh) host="${2:-}"; shift 2 ;;
	--port) port="${2:-}"; shift 2 ;;
	--local) local_mode=1; shift ;; # internal: set when this script runs on the remote end, with the four below
	--address) address="${2:-}"; shift 2 ;;
	--flash-size) fsize="${2:-}"; shift 2 ;;
	--flash-freq) ffreq="${2:-}"; shift 2 ;;
	--flash-mode) fmode="${2:-}"; shift 2 ;;
	-h | --help) usage ;;
	-*) echo "unknown option: $1" >&2; usage ;;
	*) [ -z "$image" ] || usage; image="$1"; shift ;;
	esac
done
[ -n "$image" ] || usage
[ -f "$image" ] || { echo "no such image: $image" >&2; exit 2; }

# The four flash settings, from the esp32 runner's arguments in runners.yaml (e.g. "- --esp-app-address=0x0").
if [ "$local_mode" -eq 0 ]; then
	runners="$(dirname "$image")/runners.yaml"
	[ -f "$runners" ] || { echo "no runners.yaml beside $image: pass the zephyr.bin of a Zephyr build" >&2; exit 2; }
	setting() { sed -n "s/^ *- --esp-$1=\\([^ ]*\\)$/\\1/p" "$runners" | head -n 1; }
	address="$(setting app-address)" fsize="$(setting flash-size)" ffreq="$(setting flash-freq)" fmode="$(setting flash-mode)"
	for v in "$address" "$fsize" "$ffreq" "$fmode"; do
		[ -n "$v" ] || { echo "runners.yaml has no esp32 flash settings: is this an Espressif build?" >&2; exit 2; }
	done
fi
for v in "$port" "$address" "$fsize" "$ffreq" "$fmode"; do
	case "$v" in *"'"* | *'\'* | *' '*) echo "arguments cannot contain spaces, backslashes or apostrophes" >&2; exit 2 ;; esac
done

# --- Remote: send the image and this script to HOST, run there, clean up. -----------------------------------------
if [ -n "$host" ] && [ "$local_mode" -eq 0 ]; then
	remote_image="/tmp/flash-esp.$$.bin"
	ssh "$host" "cat > '$remote_image'" < "$image" || { echo "could not copy the image to $host" >&2; exit 4; }
	args="--local '$remote_image' --address '$address' --flash-size '$fsize' --flash-freq '$ffreq' --flash-mode '$fmode'"
	[ -z "$port" ] || args="$args --port '$port'"
	output="$(mktemp "${TMPDIR:-/tmp}/flash-esp.XXXXXX")" || exit 4
	ssh "$host" "bash -s -- $args" < "$0" | tee "$output"
	rc="$(sed -n 's/^flash-esp result: \([0-9][0-9]*\)$/\1/p' "$output" | tail -n 1)"
	rm -f "$output"
	ssh "$host" "rm -f '$remote_image'" || true
	[ -n "$rc" ] || { echo "no result came back from $host: counting the flash as failed" >&2; exit 6; }
	exit "$rc"
fi

# --- Local: find esptool and the port, flash. ---------------------------------------------------------------------
esptool=""
for e in esptool esptool.py /opt/homebrew/bin/esptool /usr/local/bin/esptool "$HOME/.local/bin/esptool"; do
	if command -v "$e" > /dev/null 2>&1; then esptool="$(command -v "$e")"; break; fi
done
[ -n "$esptool" ] || { echo "esptool not found: install it where the board is plugged in" >&2; exit 3; }

if [ -z "$port" ]; then
	if [ "$(uname)" = Darwin ]; then set -- /dev/cu.usbmodem*; else set -- /dev/ttyACM*; fi
	[ -e "$1" ] || { echo "no USB serial port: is the board plugged in?" >&2; exit 2; }
	[ $# -eq 1 ] || { echo "several USB serial ports ($*): name the board's with --port" >&2; exit 2; }
	port="$1"
fi

echo "flashing $port: $address, $fsize flash, $ffreq, $fmode"
if ! "$esptool" --port "$port" --baud 921600 --before default-reset --after hard-reset write-flash -u \
	--flash-mode "$fmode" --flash-freq "$ffreq" --flash-size "$fsize" "$address" "$image"; then
	echo "esptool failed" >&2
	exit 4
fi
echo "flashed: the board has restarted into the new firmware"
exit 0

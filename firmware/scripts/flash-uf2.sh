#!/usr/bin/env bash
# Copyright (c) 2026 The syndactyl authors
# SPDX-License-Identifier: Apache-2.0
#
# Flash a UF2 image onto a board with a UF2 bootloader (the Seeed XIAO nRF52840 ships with one), plugged into this
# computer or into another one reached over ssh.
#
#   flash-uf2.sh IMAGE.uf2 [--ssh HOST] [--port PORT] [--match TEXT] [--wait SECONDS]
#
#   --ssh HOST    the board is plugged into HOST (macOS or Linux): the image and this script go there over ssh.
#   --port PORT   the board's USB serial port, when it has more than one candidate (/dev/cu.usbmodem*, /dev/ttyACM*).
#   --match TEXT  part of the board's USB product name, to tell when it is back after flashing (default: syndactyl).
#   --wait N      seconds to wait for the UF2 drive to appear (default: 10).
#
# If the board already shows as a UF2 drive (a double-tap of its reset button does that), the image is copied onto it.
# Otherwise its serial port is touched at 1200 baud, which firmware from this repo answers by restarting into the
# bootloader. Exit codes: 0 flashed and back; 2 bad arguments, or no single serial port to touch; 3 no UF2 drive
# appeared (double-tap the reset button, then run again); 4 the copy failed; 5 flashed, but the board did not come back
# with --match in its name; 6 (with --ssh) no result came back from HOST.

set -u

# Run on the far end of --ssh, report the result as the last line of output: Tailscale SSH to a Mac reports exit status 0
# whatever the command did (tailscale/tailscale#18256), so the exit status cannot carry it.
for a in "$@"; do [ "$a" = --local ] && trap 'printf "flash-uf2 result: %s\n" "$?"' EXIT; done

usage() { sed -n '8,14p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

image="" host="" port="" match="syndactyl" wait_s=10 local_mode=0
while [ $# -gt 0 ]; do
	case "$1" in
	--ssh) host="${2:-}"; shift 2 ;;
	--port) port="${2:-}"; shift 2 ;;
	--match) match="${2:-}"; shift 2 ;;
	--wait) wait_s="${2:-}"; shift 2 ;;
	--local) local_mode=1; shift ;; # internal: set when this script runs on the remote end
	-h | --help) usage ;;
	-*) echo "unknown option: $1" >&2; usage ;;
	*) [ -z "$image" ] || usage; image="$1"; shift ;;
	esac
done
[ -n "$image" ] || usage
case "$wait_s" in '' | *[!0-9]*) echo "--wait takes whole seconds" >&2; exit 2 ;; esac

# --- Remote: send the image and this script to HOST, run there, clean up. -----------------------------------------
if [ -n "$host" ] && [ "$local_mode" -eq 0 ]; then
	[ -f "$image" ] || { echo "no such image: $image" >&2; exit 2; }
	# The remote login shell may be any shell; words in single quotation marks read the same in all of them.
	for arg in "$port" "$match"; do
		case "$arg" in *"'"* | *'\'*) echo "--port and --match cannot contain quotation marks or backslashes with --ssh" >&2; exit 2 ;; esac
	done
	remote_image="/tmp/flash-uf2.$$.uf2"
	ssh "$host" "cat > '$remote_image'" < "$image" || { echo "could not copy the image to $host" >&2; exit 4; }
	args="--local '$remote_image' --match '$match' --wait '$wait_s'"
	[ -z "$port" ] || args="$args --port '$port'"
	output="$(mktemp "${TMPDIR:-/tmp}/flash-uf2.XXXXXX")" || exit 4
	ssh "$host" "bash -s -- $args" < "$0" | tee "$output"
	rc="$(sed -n 's/^flash-uf2 result: \([0-9][0-9]*\)$/\1/p' "$output" | tail -n 1)"
	rm -f "$output"
	ssh "$host" "rm -f '$remote_image'" || true
	[ -n "$rc" ] || { echo "no result came back from $host: counting the flash as failed" >&2; exit 6; }
	exit "$rc"
fi

[ -f "$image" ] || { echo "no such image: $image" >&2; exit 2; }
os="$(uname)"

uf2_drives() {
	local d
	if [ "$os" = Darwin ]; then
		set -- /Volumes/*
	else
		set -- "/media/${USER:-}"/* "/run/media/${USER:-}"/*
	fi
	for d in "$@"; do [ -f "$d/INFO_UF2.TXT" ] && printf '%s\n' "$d"; done
}

board_is_up() {
	if [ "$os" = Darwin ]; then
		ioreg -p IOUSB -w0 | grep -qF -- "$match"
	else
		grep -qsF -- "$match" /sys/bus/usb/devices/*/product
	fi
}

wait_for_drive() { # $1 seconds
	local i=0 drives
	while [ "$i" -lt "$1" ]; do
		drives="$(uf2_drives)"
		[ -n "$drives" ] && { printf '%s\n' "$drives"; return 0; }
		sleep 1; i=$((i + 1))
	done
	return 1
}

drives="$(uf2_drives)"
if [ -z "$drives" ]; then
	if [ -z "$port" ]; then
		if [ "$os" = Darwin ]; then set -- /dev/cu.usbmodem*; else set -- /dev/ttyACM*; fi
		[ -e "$1" ] || { echo "no UF2 drive and no USB serial port: is the board plugged in? Or double-tap its reset button." >&2; exit 3; }
		[ $# -eq 1 ] || { echo "several USB serial ports ($*): name the board's with --port" >&2; exit 2; }
		port="$1"
	fi
	echo "touching $port at 1200 baud"
	if [ "$os" = Darwin ]; then stty -f "$port" 1200; else stty -F "$port" 1200; fi
	drives="$(wait_for_drive "$wait_s")" || {
		echo "no UF2 drive after ${wait_s}s: double-tap the board's reset button, then run again" >&2
		exit 3
	}
fi

[ "$(printf '%s\n' "$drives" | wc -l)" -eq 1 ] || { printf 'several UF2 drives, leave one plugged in:\n%s\n' "$drives" >&2; exit 2; }
drive="$drives"
echo "UF2 drive: $drive ($(grep -i '^Board-ID' "$drive/INFO_UF2.TXT" | tr -d '\r'))"

# The bootloader restarts the board as soon as the image is written, so the copy can report an error after it worked;
# the drive going away and the board coming back is what counts.
# macOS also writes an AppleDouble "._" file beside the image (even with cp -X); the bootloader skips it, since its data
# carries no UF2 block markers.
cp "$image" "$drive/" 2>/dev/null
copy_rc=$?
[ "$os" = Darwin ] || sync

i=0
while [ -d "$drive" ] && [ "$i" -lt 15 ]; do sleep 1; i=$((i + 1)); done
if [ -d "$drive" ]; then
	echo "the UF2 drive is still there 15s after the copy (cp exit $copy_rc): the image was not taken" >&2
	exit 4
fi

i=0
while ! board_is_up && [ "$i" -lt 10 ]; do sleep 1; i=$((i + 1)); done
if board_is_up; then
	echo "flashed: the board is back as a USB device matching \"$match\""
	exit 0
fi
echo "flashed, but no USB device matching \"$match\" came back within 10s" >&2
exit 5

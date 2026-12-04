#!/bin/sh
# Copyright (c) 2026 The syndactyl authors
# SPDX-License-Identifier: Apache-2.0
#
# Start the helper at login and keep it running (a per-user launch agent), logging to
# ~/Library/Logs/syndactyl/c6-bridge.log. The built helper beside this script is copied to
# ~/Library/Application Support/syndactyl/, so the agent does not depend on where the checkout is. Run on the Mac the
# board is plugged into; run again after rebuilding the helper to install and restart it; "install-login-item.sh
# remove" takes the agent away (the copy stays). Other arguments go to the helper, for example the board's port
# ("install-login-item.sh /dev/cu.usbmodem1101") when another board is plugged in too.
set -eu
label=org.syndactyl.c6-bridge
here=$(cd "$(dirname "$0")" && pwd)
plist="$HOME/Library/LaunchAgents/$label.plist"
logdir="$HOME/Library/Logs/syndactyl"
bindir="$HOME/Library/Application Support/syndactyl"
domain="gui/$(id -u)"

launchctl bootout "$domain/$label" 2>/dev/null || true
if [ "${1:-}" = remove ]; then
	rm -f "$plist"
	echo "removed $label"
	exit 0
fi
[ -x "$here/syndactyl-c6-bridge" ] || { echo "build the helper first: $here/build.sh" >&2; exit 2; }
mkdir -p "$logdir" "$bindir" "$HOME/Library/LaunchAgents"
args=""
for a in "$@"; do args="$args<string>$a</string>"; done
cp "$here/syndactyl-c6-bridge" "$bindir/syndactyl-c6-bridge"
cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>$label</string>
	<key>ProgramArguments</key><array><string>$bindir/syndactyl-c6-bridge</string>$args</array>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><true/>
	<key>ThrottleInterval</key><integer>10</integer>
	<key>StandardOutPath</key><string>$logdir/c6-bridge.log</string>
	<key>StandardErrorPath</key><string>$logdir/c6-bridge.log</string>
	<key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
PLIST
launchctl bootstrap "$domain" "$plist"
echo "started $label; log: $logdir/c6-bridge.log"
